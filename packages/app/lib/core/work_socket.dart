import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'api.dart' show globalP2pOnly;
import 'camera_socket.dart' show LensLinkState;
import 'global_link.dart';

/// 「工作(Beta)」websocket client.
///
/// Engineering guards mirror CameraSocket (they were paid for there):
/// - exponential reconnect backoff, capped;
/// - app-level ping/pong keepalive (10s) with a half-open watchdog that only
///   fires after we've SEEN a pong (older hosts answer everything, so the
///   pong gate keeps the verdict honest);
/// - identity guard: a replaced connection's late onDone/onError/frames must
///   never touch the new one's state (subscription is cancelled on takeover
///   AND every callback checks `identical(ws, _ws)`);
/// - never `await sink.close()` — a black-holed LAN peer must not wedge us.
class WorkSocket {
  WorkSocket({required this.host, required this.port, required this.deviceId, required this.token, required this.onFrame, this.scheme = 'http'});

  final String host;
  final int port;
  /// 'http'（默认，ws://）或 'https'（远程，wss://）。
  final String scheme;
  final String deviceId;
  final String token;

  /// Every JSON text frame the host sends, already decoded.
  final void Function(Map<String, dynamic> frame) onFrame;

  /// True while the last disconnect was a 4003 "work beta off on the PC"
  /// close: the session list shows a dedicated hint instead of a generic
  /// "未连接" (the phone side is on, but the PC side is off — a state the
  /// user can actually fix, unlike a flaky link).
  final ValueNotifier<bool> hostRefused = ValueNotifier(false);

  /// True while the host closed us with 4009 "relay-blocked": 「仅 P2P 直连」
  /// 开启且电脑端检测到当前 EasyTier 连接经中继转发（非 P2P）——不是网络
  /// 故障，重连循环继续跑，打洞直连恢复后自动接回。
  final ValueNotifier<bool> relayBlocked = ValueNotifier(false);
  /// Fired once per teardown caused by the LINK dying (dispose() suppresses
  /// it): the store raises an in-chat "connection lost" banner, since the
  /// streaming row and the stop button would otherwise look alive while
  /// nothing can reach the host.
  void Function()? onDisconnected;

  /// 定时重连前的钩子（autoSelect）：参数是连续失败次数，返回 true 表示
  /// 钩子已接管（切换到了别的 receiver，本 socket 已被 detach）。工作页
  /// 用它把「自动选择可用连接」接入重连链路；取景页不走这条路径。
  Future<bool> Function(int attempt)? beforeReconnect;

  WebSocketChannel? _ws;
  StreamSubscription<dynamic>? _sub;
  Timer? _reconnect;
  Timer? _ping;
  DateTime _lastInbound = DateTime.now();
  bool _pongSeen = false;
  bool _closedByUser = false;
  bool _connecting = false;
  int _sendDrops = 0;
  // host closed us with 4003 (work beta off on the PC side): the timer-driven
  // retry loop pauses — reconnecting is futile until the host flips the
  // switch — while user-driven kicks still retry once.
  bool _hostRefused = false;
  int _attempt = 0;
  /// Set once by [dispose]: after it, connect()/kick() must stay no-ops.
  /// Without it a late reconnect timer or foreground kick could dial a fresh
  /// socket after teardown (the store dropped its reference — an unkillable
  /// orphan link).
  bool _disposed = false;

  static const _pingEvery = Duration(seconds: 10);
  static const _halfOpenAfter = Duration(seconds: 30);

  bool get isConnected => _ws != null;

  /// A socket object can outlive the link it represents (Windows S0 sleep,
  /// Wi-Fi power-save, a suspended host): the sink still accepts writes but
  /// nothing reaches the other side. Treat 30s without ANY inbound frame as
  /// stale — the host answers the 10s app ping, so a healthy link never gets
  /// close to this threshold.
  bool get isLinkStale =>
      _ws != null &&
      DateTime.now().difference(_lastInbound) > _halfOpenAfter;

  Future<void> connect() async {
    if (_disposed) return;
    if (_connecting || _ws != null) return;
    _closedByUser = false;
    _connecting = true;
    final wsScheme = scheme == 'https' ? 'wss' : 'ws';
    final p2pQuery = globalP2pOnly ? '&p2pOnly=1' : '';
    final url = Uri.parse('$wsScheme://$host:$port/ws/work?deviceId=$deviceId&token=$token$p2pQuery');
    WebSocketChannel? ws;
    try {
      ws = WebSocketChannel.connect(url);
      await ws.ready.timeout(const Duration(seconds: 6));
    } catch (_) {
      // handshake timed out or threw: the channel may still complete its TCP
      // handshake in the background — drop it or it lingers forever (the
      // CameraSocket lesson: a LAN SYN black hole holds these indefinitely)
      try {
        unawaited(ws?.sink.close());
      } catch (_) {}
      _connecting = false;
      _scheduleReconnect();
      return;
    }
    _connecting = false;
    // user detached while the handshake was in flight — tear down at once
    if (_closedByUser) {
      try {
        ws.sink.close();
      } catch (_) {}
      return;
    }
    // retire the ghost of a previous connection BEFORE this one takes over:
    // cancel its listeners (its late onDone/onError must never tear down the
    // state of the new link) and drop the socket WITHOUT awaiting
    final oldSub = _sub;
    _sub = null;
    try {
      unawaited(oldSub?.cancel());
    } catch (_) {}
    final prev = _ws;
    if (prev != null && !identical(prev, ws)) {
      try {
        prev.sink.close();
      } catch (_) {}
    }
    _ws = ws;
    _attempt = 0;
    _lastInbound = DateTime.now();
    _pongSeen = false;
    _sendDrops = 0;
    hostRefused.value = false;
    relayBlocked.value = false;
    globalWorkLink.value = LensLinkState.connected;
    _ping = Timer.periodic(_pingEvery, (_) => _tick());
    _sub = ws.stream.listen(
      (data) {
        // identity guard: stale traffic from a replaced connection must not
        // feed the keepalive timers or the store
        if (!identical(ws, _ws)) return;
        _lastInbound = DateTime.now();
        if (data is! String) return;
        try {
          final frame = jsonDecode(data);
          if (frame is Map<String, dynamic>) {
            if (frame['type'] == 'pong') {
              _pongSeen = true;
              return;
            }
            onFrame(frame);
          }
        } catch (_) {
          // a malformed frame must never kill the link
        }
      },
      onError: (_) {
        if (!identical(ws, _ws)) return;
        _teardown(reconnect: true);
      },
      onDone: () {
        // identity guard: onDone of an ABANDONED socket (one replaced by a
        // newer connection, or whose sink.close() only completed after the
        // network healed) arrives late — it must never tear down the CURRENT
        // healthy link
        if (!identical(ws, _ws)) return;
        if (ws?.closeCode == 4003) {
          _teardown(reconnect: false);
          _hostRefused = true;
          hostRefused.value = true;
          return;
        }
        if (ws?.closeCode == 4009) {
          // 仅 P2P 直连：电脑端检测到经中继转发，主动断开；继续按退避重连，
          // 打洞直连恢复后自动接回。
          relayBlocked.value = true;
          _teardown(reconnect: true);
          return;
        }
        _teardown(reconnect: !_closedByUser);
      },
      cancelOnError: true,
    );
  }

  void _tick() {
    if (_ws == null) return;
    final silentFor = DateTime.now().difference(_lastInbound);
    // With a pong seen, silence is conclusive at 30s. Without one (host asleep
    // before the first pong ever arrived) the old gate disabled recovery
    // forever; fall back to a slightly longer 45s verdict, still far below the
    // 90s host eviction and the user's "message swallowed" tolerance.
    if ((_pongSeen && silentFor > _halfOpenAfter) ||
        (!_pongSeen && silentFor > _noPongAfter)) {
      _teardown(reconnect: true);
      return;
    }
    send({'type': 'ping'});
  }

  static const _noPongAfter = Duration(seconds: 45);

  /// Foreground/send preflight: a healthy socket is reused; a stale one is
  /// torn down and redialed synchronously so the caller's next write cannot
  /// disappear into a dead sink.
  Future<bool> revive({Duration timeout = const Duration(seconds: 6)}) async {
    if (_disposed) return false;
    if (_ws != null && !isLinkStale) return true;
    if (_ws != null) _teardown(reconnect: false);
    _reconnect?.cancel();
    _reconnect = null;
    _hostRefused = false;
    final deadline = DateTime.now().add(timeout);
    if (_connecting) {
      while (_connecting && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 30));
      }
    }
    if (_ws == null) await connect();
    while (_ws == null && _connecting && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 30));
    }
    return _ws != null;
  }

  void send(Map<String, dynamic> frame) {
    final ws = _ws;
    if (ws == null) return;
    try {
      ws.sink.add(jsonEncode(frame));
    } catch (_) {
      // send failures surface through onDone/onError teardown; count them so
      // a silently-dead link leaves a trace in the debug log
      _sendDrops++;
      if (_sendDrops <= 3 || _sendDrops % 50 == 0) debugPrint('WorkSocket: send drop #$_sendDrops');
    }
  }

  void _teardown({required bool reconnect}) {
    _ping?.cancel();
    _ping = null;
    // detach the listeners FIRST: a cancelled subscription never fires
    // onDone, so the dead link can't re-enter the teardown after us
    // (same order as CameraSocket._abortConnection: local var + null out
    // BEFORE the fire-and-forget cancel, so a re-entrant callback can't
    // see a stale sub)
    final sub = _sub;
    _sub = null;
    unawaited(sub?.cancel());
    final ws = _ws;
    _ws = null;
    globalWorkLink.value = LensLinkState.disconnected;
    if (!_closedByUser) onDisconnected?.call();
    if (ws != null) {
      // fire-and-forget close: awaiting a dead peer's ack on a LAN black hole
      // would stall this zone (CameraSocket lesson)
      try {
        ws.sink.close();
      } catch (_) {}
    }
    if (reconnect && !_closedByUser) _scheduleReconnect();
  }

  void _scheduleReconnect() {
    if (_closedByUser || _hostRefused || _reconnect != null) return;
    _attempt++;
    final delay = Duration(milliseconds: (500 * (_attempt + 1)).clamp(500, 5000));
    _reconnect = Timer(delay, () {
      _reconnect = null;
      unawaited(_reconnectNow());
    });
  }

  /// 定时重连的一次尝试：先给 [beforeReconnect] 一次接管机会（autoSelect
  /// 可能在别的 receiver 上重建了链路），否则按原语义 dial。
  Future<void> _reconnectNow() async {
    final hook = beforeReconnect;
    if (hook != null) {
      try {
        if (await hook(_attempt)) return;
      } catch (_) {
        // 钩子异常绝不能打断重连循环
      }
    }
    if (_disposed || _ws != null || _connecting) return;
    await connect();
  }

  /// Foreground/route-return kick: retry NOW instead of waiting out the timer.
  void kick() {
    if (_disposed) return;
    if (_ws != null) {
      // Foreground return: a stale object means the OS/network suspended the
      // link; redial instead of feeding a ping into a dead sink.
      if (isLinkStale) {
        unawaited(revive());
        return;
      }
      // connected: probe liveness immediately instead of waiting for the next
      // heartbeat tick (same as CameraSocket.kick) — a pong refreshes
      // _lastInbound; a dead link lets the watchdog converge sooner
      send({'type': 'ping'});
      return;
    }
    if (_connecting) return;
    _reconnect?.cancel();
    _reconnect = null;
    _hostRefused = false; // user-driven retry: the host beta may be back on
    connect();
  }

  void dispose() {
    _disposed = true;
    _closedByUser = true;
    _reconnect?.cancel();
    _reconnect = null;
    _teardown(reconnect: false);
  }
}
