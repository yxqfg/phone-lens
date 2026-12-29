import 'package:flutter/material.dart';
import 'package:device_info_plus/device_info_plus.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:uuid/uuid.dart';

import '../../core/api.dart';
import '../../ui/background_art.dart';

/// 解析扫码得到的 lensmate://pair 配对 payload（纯函数，便于单测）。
///
/// v1 = 旧局域网码（http / lan）；v2 = 1.3.7 远程/虚拟网码：
/// - `lan=1`（host 的虚拟网配对码）：按局域网语义处理——不要求「远程连接」
///   开关、存 transport=lan（保留取景推流预览）；
/// - 其余（远程码）：scheme 由 payload 决定（http/https），transport=remote。
class PairScanInfo {
  final int version;
  final String? host;
  final int? port;
  final String? code;
  final String scheme;
  final String transport;

  /// true = 虚拟网配对码（v2&lan=1）：记录要打「远程(虚拟网)」标志。
  final bool virtualLan;
  const PairScanInfo({
    required this.version,
    required this.host,
    required this.port,
    required this.code,
    required this.scheme,
    required this.transport,
    required this.virtualLan,
  });
}

PairScanInfo? parsePairScanPayload(String raw) {
  final uri = Uri.tryParse(raw);
  if (uri == null || !raw.startsWith('lensmate://pair')) return null;
  final v = int.tryParse(uri.queryParameters['v'] ?? '1') ?? 1;
  final virtualLan = v == 2 && uri.queryParameters['lan'] == '1';
  final remote = v == 2 && !virtualLan;
  return PairScanInfo(
    version: v,
    host: uri.queryParameters['host'],
    port: int.tryParse(uri.queryParameters['port'] ?? ''),
    code: uri.queryParameters['code'],
    scheme: remote ? (uri.queryParameters['scheme'] == 'http' ? 'http' : 'https') : 'http',
    transport: remote ? 'remote' : 'lan',
    virtualLan: virtualLan,
  );
}

/// Scan the pairing QR (lensmate://pair?v=1&host=..&port=..&code=..), or fall
/// back to manual host:port:code entry. On success the receiver is stored
/// (active) and [onPaired] fires; pushed instances pop themselves.
class PairScreen extends StatefulWidget {
  final LensStore store;
  final VoidCallback? onPaired;
  const PairScreen({super.key, required this.store, this.onPaired});

  @override
  State<PairScreen> createState() => _PairScreenState();
}

class _PairScreenState extends State<PairScreen> {
  final _api = LensApi();
  final _manual = TextEditingController();
  bool _busy = false;
  String? _error;
  bool _showManual = false;
  Key _scannerKey = UniqueKey();
  /// Payload whose pairing last FAILED, plus when and why. The scanner
  /// re-detects the same QR several times a second and the receiver
  /// rate-limits failed attempts (10/min), so an identical payload is ignored
  /// while cooling down. Unlike a permanent latch the cooldown EXPIRES — the
  /// same QR becomes scannable again automatically, and the retry button
  /// clears it at once — so a failed scan never bricks scanning until the
  /// app restarts (the old `_failedPayload`-forever bug).
  String? _failedPayload;
  DateTime? _failedAt;
  bool _rateLimited = false;
  static const _retryCooldown = Duration(seconds: 12);
  static const _rateLimitCooldown = Duration(seconds: 60);

  @override
  void dispose() {
    _api.dispose();
    _manual.dispose();
    super.dispose();
  }

  Future<String> _deviceName() async {
    final stored = widget.store.deviceName;
    if (stored.isNotEmpty && stored != 'phone') return stored;
    try {
      final info = await DeviceInfoPlugin().androidInfo;
      final model = info.model.trim();
      if (model.isNotEmpty) {
        await widget.store.setDeviceName(model);
        return model;
      }
    } catch (_) {}
    return 'Android ${DateTime.now().millisecondsSinceEpoch % 1000}';
  }

  Future<void> _pair({
    required String host,
    required int port,
    required String code,
    String scheme = 'http',
    String transport = 'lan',
    bool viaVirtual = false,
    String? payload,
  }) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      // REUSE the persisted device identity: re-pairing the same PC must
      // refresh the token on the SAME host-side record, not spawn a new one.
      // 远程配对（1.3.7）用独立的 remoteDeviceId：host 按 deviceId 覆盖式
      // upsert，若与局域网共用同一个 id，两条连接会互顶 token。
      final isRemote = transport == 'remote';
      var deviceId = isRemote ? widget.store.remoteDeviceId : widget.store.deviceId;
      if (deviceId.isEmpty) {
        deviceId = const Uuid().v4();
        if (isRemote) {
          await widget.store.setRemoteDeviceId(deviceId);
        } else {
          await widget.store.setDeviceId(deviceId);
        }
      }
      final deviceName = await _deviceName();
      final result = await _api.pair(
        host: host,
        port: port,
        code: code,
        deviceId: deviceId,
        deviceName: deviceName,
        deviceModel: deviceName, // host may uniquify duplicate names
        scheme: scheme,
        transport: transport,
      );
      // adopt the receiver's preview budgets + upload limits
      final pv = result.preview;
      await widget.store.savePreviewParams({
        'maxShort': pv.maxHeight < pv.maxWidth ? pv.maxHeight : pv.maxWidth,
        'maxLong': pv.maxHeight < pv.maxWidth ? pv.maxWidth : pv.maxHeight,
        'fps': pv.fps,
        'quality': pv.jpegQuality,
      });
      await widget.store.saveLimits(
        result.maxUploadBytes,
        maxVideoUploadBytes: result.maxVideoUploadBytes,
      );
      // 虚拟网配对码（lan=1）：transport 仍为 lan（可推流、免远程开关），
      // 但记录带「远程(虚拟网)」标志，UI 用地球图标区分普通局域网电脑。
      if (viaVirtual) result.server.virtualNet = true;
      await widget.store.addServer(result.server);
      widget.onPaired?.call();
      if (!mounted) return;
      if (Navigator.of(context).canPop()) Navigator.of(context).pop();
    } catch (e) {
      _failedPayload = payload;
      _failedAt = DateTime.now();
      _rateLimited = e is LensApiError && e.code == 'RATE_LIMITED';
      if (mounted) setState(() => _error = _pairErrorText(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Human-readable pairing failures — raw exceptions (SocketException,
  /// FormatException) and raw host error codes must not reach the user.
  String _pairErrorText(Object e) {
    if (e is LensApiError) {
      switch (e.code) {
        case 'PAIR_CODE_INVALID':
          return '配对码错误。若多次失败,请在电脑端刷新二维码后再扫。';
        case 'PAIR_CODE_EXPIRED':
          return '配对码已过期,请在电脑端刷新二维码后重新扫码。';
        case 'RATE_LIMITED':
          return '尝试过于频繁,请等待一分钟后重试。';
        case 'P2P_RELAY_BLOCKED':
          return '当前网络经中继转发(非 P2P 直连),已按「仅 P2P 直连」设置拒绝;请等待打洞直连成功后再试,或到 设置 → 连接与配对 关闭该限制。';
        case 'PAIR_FAILED':
          return e.message; // already human-readable (non-pairing service)
        default:
          return '配对失败(${e.code})';
      }
    }
    final msg = e.toString();
    if (msg.contains('SocketException') || msg.contains('TimeoutException') || msg.contains('timed out')) {
      return '连接失败:请确认手机与电脑在同一网络,地址端口无误。';
    }
    return '配对失败: $msg';
  }

  void _onScan(String raw) {
    final info = parsePairScanPayload(raw);
    if (info == null) return;
    // protocol version gate: a future host format must fail loudly, not
    // parse into wrong fields. v=1 = LAN (旧), v=2 = 远程/虚拟网（1.3.7）。
    if (info.version > 2) {
      if (mounted && _error != '电脑端 PhoneLens 版本过新,请更新手机 App 后再配对。') {
        setState(() => _error = '电脑端 PhoneLens 版本过新,请更新手机 App 后再配对。');
      }
      return;
    }
    // 只有真正的远程码（v2 且无 lan=1）需要「远程连接」开关；虚拟网配对码
    // （v2&lan=1）按局域网语义处理，扫码即可。
    if (info.version == 2 &&
        info.transport == 'remote' &&
        !widget.store.remoteEnabled) {
      if (mounted && _error != '远程连接未开启:请先到 设置 → 连接与配对 开启「远程连接」。') {
        setState(() => _error = '远程连接未开启:请先到 设置 → 连接与配对 开启「远程连接」。');
      }
      return;
    }
    // Already tried and failed recently: skip while cooling down (same-QR
    /// re-detections would otherwise burn the receiver's rate-limit budget),
    /// but let it through once the cooldown expires so the scanner recovers
    /// by itself. RATE_LIMITED cools down longer — retrying sooner is futile.
    if (raw == _failedPayload && _failedAt != null) {
      final cooldown = _rateLimited ? _rateLimitCooldown : _retryCooldown;
      if (DateTime.now().difference(_failedAt!) < cooldown) return;
    }
    final host = info.host;
    final port = info.port;
    final code = info.code;
    if (host == null || port == null || code == null) return;
    _pair(
      host: host,
      port: port,
      code: code,
      scheme: info.scheme,
      transport: info.transport,
      viaVirtual: info.virtualLan,
      payload: raw,
    );
  }

  void _onManual() {
    var text = _manual.text.trim();
    var scheme = 'http';
    var transport = 'lan';
    // 1.3.7 远程：接受 https://host:port:code（或 http://...）；需要先打开
    // 「远程连接」开关，否则明确拒绝——默认关闭时旧行为完全不变。
    final m = RegExp(r'^(https?)://', caseSensitive: false).firstMatch(text);
    if (m != null) {
      if (!widget.store.remoteEnabled) {
        setState(() => _error = '远程连接未开启:请先到 设置 → 连接与配对 开启「远程连接」。');
        return;
      }
      scheme = m.group(1)!.toLowerCase();
      transport = 'remote';
      text = text.substring(m.end);
    }
    final defaultPort = transport == 'remote' ? (scheme == 'https' ? 443 : 80) : 8791;
    // IPv6 字面量必须写成 [addr]:port:code（或 [addr]:code）——地址里的冒号
    // 和分隔符冲突，方括号是唯一无歧义的写法；PairedServer 存裸地址并在
    // 拼 URL 时自动包 []。
    String? host;
    int? port;
    String? code;
    if (text.startsWith('[')) {
      final close = text.indexOf(']');
      if (close <= 1) {
        setState(() => _error = 'IPv6 地址格式错误:应为 [地址]:端口:配对码');
        return;
      }
      host = text.substring(1, close);
      final rest = text.substring(close + 1);
      if (!rest.startsWith(':')) {
        setState(() => _error = 'IPv6 地址格式错误:应为 [地址]:端口:配对码');
        return;
      }
      final tail = rest.substring(1).split(':');
      if (tail.length == 2) {
        port = int.tryParse(tail[0]);
        code = tail[1];
      } else if (tail.length == 1) {
        port = defaultPort;
        code = tail[0];
      }
    } else {
      // accept "host:port:code" or "host:code" (default port)
      final parts = text.split(':');
      if (parts.length == 3) {
        host = parts[0];
        port = int.tryParse(parts[1]);
        code = parts[2];
      } else if (parts.length == 2) {
        host = parts[0];
        port = defaultPort;
        code = parts[1];
      }
    }
    if (host == null || code == null) {
      setState(() => _error = '格式:主机:端口:配对码 或 主机:配对码(默认端口 8791);远程: https://域名:443:配对码;IPv6: [地址]:端口:配对码');
      return;
    }
    if (port == null) {
      setState(() => _error = '端口格式错误:应为数字(如 8791)');
      return;
    }
    _pair(
      host: host,
      port: port,
      code: code,
      scheme: scheme,
      transport: transport,
      payload: 'manual:$scheme://${authorityForHost(host)}:$port:$code',
    );
  }

  /// Manual "重试扫码": clear the failure latch so the very next detection
  /// (same QR or not) fires a pairing attempt immediately.
  void _clearScanFailure() {
    setState(() {
      _failedPayload = null;
      _failedAt = null;
      _rateLimited = false;
      _error = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('PhoneLens 配对')),
      body: Stack(
        children: [
          const BackgroundArt(widthFactor: 0.42),
          Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  '扫描电脑端 dsh 悬浮窗或终端里展示的配对二维码',
                  style: Theme.of(context).textTheme.bodyMedium,
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 12),
                Expanded(
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(16),
                    child: Stack(
                      children: [
                        MobileScanner(
                          key: _scannerKey,
                          onDetect: (capture) {
                            final raw = capture.barcodes.firstOrNull?.rawValue;
                            if (raw != null) _onScan(raw);
                          },
                          errorBuilder: (context, error, child) => _ScannerError(
                            error: error,
                            onRetry: () {
                              // give the failing scanner controller a beat to fully
                              // release the camera before the keyed rebuild binds it
                              // again — an immediate rebuild re-raised "camera in use"
                              Future.delayed(const Duration(milliseconds: 300), () {
                                if (mounted) setState(() => _scannerKey = UniqueKey());
                              });
                            },
                          ),
                        ),
                        if (_busy)
                          Container(
                            color: Colors.black54,
                            child: const Center(child: CircularProgressIndicator()),
                          ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                if (_error != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Column(
                      children: [
                        Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error), textAlign: TextAlign.center),
                        TextButton.icon(
                          onPressed: _busy ? null : _clearScanFailure,
                          icon: const Icon(Icons.refresh, size: 18),
                          label: const Text('重试扫码'),
                        ),
                      ],
                    ),
                  ),
                TextButton(
                  onPressed: () => setState(() => _showManual = !_showManual),
                  child: Text(_showManual ? '收起手动输入' : '手动输入配对码'),
                ),
                if (_showManual) ...[
                  TextField(
                    controller: _manual,
                    decoration: const InputDecoration(
                      labelText: '主机:端口:配对码',
                      hintText: '192.168.1.20:8791:12345678',
                      helperText: '远程(需开启远程连接): https://域名:443:配对码',
                      border: OutlineInputBorder(),
                    ),
                    onSubmitted: (_) => _onManual(),
                  ),
                  const SizedBox(height: 8),
                  FilledButton(onPressed: _busy ? null : _onManual, child: const Text('配对')),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

extension<T> on List<T> {
  T? get firstOrNull => isEmpty ? null : first;
}

/// Actionable scanner error surface: readable cause + retry, replacing the
/// bare exclamation placeholder.
class _ScannerError extends StatelessWidget {
  final Object error;
  final VoidCallback onRetry;
  const _ScannerError({required this.error, required this.onRetry});

  @override
  Widget build(BuildContext context) {
    final msg = error.toString();
    String hint;
    if (msg.contains('permissionDenied') || msg.contains('PermissionDenied')) {
      hint = '相机权限被拒绝。请在系统设置中允许 PhoneLens 使用相机。';
    } else if (msg.contains('Unspecified') || msg.contains('camera') || msg.contains('Camera')) {
      hint = '相机启动失败,可能被其他应用占用。';
    } else {
      hint = '扫码相机初始化失败。';
    }
    return InkWell(
      onTap: onRetry,
      child: ColoredBox(
        color: Colors.black,
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.no_photography, size: 48, color: Colors.white70),
              const SizedBox(height: 12),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 24),
                child: Text(hint, textAlign: TextAlign.center, style: const TextStyle(color: Colors.white70)),
              ),
              const SizedBox(height: 8),
              FilledButton.tonal(onPressed: onRetry, child: const Text('点击重试')),
              const SizedBox(height: 8),
              TextButton(
                onPressed: () => openAppSettings(),
                child: const Text('打开应用设置', style: TextStyle(fontSize: 12)),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
