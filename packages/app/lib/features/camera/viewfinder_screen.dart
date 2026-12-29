import 'dart:async';
import 'dart:io';

import 'package:camera/camera.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image/image.dart' as img;
import 'package:image_picker/image_picker.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:sensors_plus/sensors_plus.dart';
import 'package:vibration/vibration.dart';

import '../../core/api.dart';
import '../../core/camera_socket.dart';
import '../../core/quality_options.dart';
import '../../core/gallery_pick.dart';
import '../work/work_store.dart';
import '../../core/jpeg.dart';
import '../../core/preview_encoder.dart';
import '../../core/routes.dart';
import '../../core/global_link.dart';
import '../../core/upload_queue.dart';
import '../../core/video_quality.dart';
import '../../ui/background_art.dart';
import '../../ui/theme_tokens.dart';
// A组断点契约（只读引用）：isWideLayout(width, height) — 宽>高 或 width>=600。
// 该文件由 A 组新建，构建门统一验证签名。
import '../../ui/breakpoints.dart';
import '../pair/pair_screen.dart';
import '../upload/upload_queue_screen.dart';
import 'crop_screen.dart';

/// Preview-stream quality tiers (Settings → 拍摄与上传 → 推流画质) mapped to
/// the per-frame encode params (maxShort, maxLong, quality, fps). Long-edge
/// targets ride the native encoder's integer-downsample ladder (sensor 1280 →
/// scale 1/2/3), so the effective sizes land exactly on 320×180 / 427×240 /
/// 1280×720. "medium" is intentionally absent from this table: it means
/// "keep the host-pushed params untouched" (the historical behaviour).
const _previewTierParams = <String, (int, int, int, int)>{
  LensStore.previewQualityUltraLow: (180, 320, 45, 8),
  LensStore.previewQualityLow: (270, 480, 60, 10),
  LensStore.previewQualityHigh: (720, 1280, 80, 10),
};

/// Camera-app style viewfinder: full-ratio (never cropped) preview with
/// translucent top/bottom chrome floating OVER the video, so what you frame
/// is exactly what the photo contains.
///
/// RouteAware: the pairing screen's QR scanner competes for the SAME back
/// camera (both via CameraX, one process). When a route covers us we release
/// the camera; when it pops we reacquire — otherwise the scanner's unbind
/// leaves our preview frozen and takePicture broken until app restart.
class ViewfinderScreen extends StatefulWidget {
  final LensStore store;
  const ViewfinderScreen({super.key, required this.store});

  @override
  State<ViewfinderScreen> createState() => _ViewfinderScreenState();
}

class _ViewfinderScreenState extends State<ViewfinderScreen>
    with WidgetsBindingObserver, RouteAware {
  final _api = sharedLensApi; // long-lived shared client (never disposed here)
  CameraController? _camera;
  bool _cameraReady = false;
  String? _cameraError;
  /// 非 null 表示当前 controller 按录像目标档位打开（_initCamera 用）；
  /// 录像结束/失败后回到 null（恢复默认 high 摄影档）。
  ResolutionPreset? _cameraPresetOverride;
  /// 最近一次提交的 controller 实际请求的 ResolutionPreset。
  ResolutionPreset _activePreset = ResolutionPreset.high;
  bool _streaming = false;
  /// True while the host has parked this phone's preview (another device owns it).
  bool _hostPaused = false;
  /// True once the user explicitly stopped the preview. Auto-resume paths
  /// (crop return, app foreground, ws reconnect handshake) must respect it —
  /// only an explicit "启动预览" or "设为主机" clears it.
  bool _userStopped = false;
  // focus interaction (opt-in; pure mode = no focus UI/gestures)
  Offset? _focusLocal;
  bool _focusLocked = false;
  bool _showFocus = false;
  Timer? _focusHideTimer;
  // ── pinch zoom ────────────────────────────────────────────────────────────
  // Camera2 zoom ratio (what setZoomLevel speaks): the OS transparently does
  // the multi-camera switch, so within the optical range of a multi-lens
  // phone this IS the optical magnification — the pill just reports it. The
  // ValueNotifier keeps pinch updates off the whole-screen rebuild path.
  final ValueNotifier<double> _zoom = ValueNotifier(1.0);
  double? _zoomMin; // null = this device has no zoom control
  double? _zoomMax;
  double? _scaleStartZoom;
  // ── flash (off → auto → torch cycle) ─────────────────────────────────────
  // torch = always-on light (preview AND photos); auto = the OS fires the
  // flash at capture time when the scene is dark. Torch dies with the idle
  // auto-off (camera release) and comes back on revive via _applyFlash.
  FlashMode _flash = FlashMode.off;
  // ── front/back lens ─────────────────────────────────────────────────────
  // Which direction the NEXT camera open prefers (user toggle or a host
  // phone_camera_lens command). Switching re-runs _initCamera, which picks
  // the preferred direction from availableCameras() and falls back to
  // whatever exists when the device only has one side. Cached so the UI
  // can hide the toggle on single-camera devices.
  CameraLensDirection _lensPref = CameraLensDirection.back;
  Set<CameraLensDirection> _availableDirections = const {};
  bool _lensSwitching = false;
  bool _sending = false;
  bool _cropBeforeSend = false;
  // ── 视频录制状态机（1.3.7：长按快门 1.5s 开始 / 点击快门停止）──────────
  bool _recording = false;
  bool _recordingBusy = false; // 录像启停 / 恢复相机进行中（快门显示 busy）
  bool _holdingShutter = false; // 按住快门中（显示「继续按住 1.5 秒」提示）
  DateTime? _recordingStartedAt;
  Timer? _recordingTicker;
  Duration _recordingElapsed = Duration.zero;
  String _recordingQuality = LensStore.videoQuality720; // 本次录制档位（写历史用）
  bool _streamBeforeRecording = false; // 录像前的推流意图（录完恢复）
  bool _releaseWhenRecordingEnds = false; // 录制中挂起相机：停录完再释放
  // ── host capture settings ("电脑端收到图片后…" sheet) ──────────────────────
  // Last value mirrored from the host: the sheet opens on this snapshot while
  // a fresh GET runs, and WS broadcasts keep it current after phone/PC edits.
  HostCaptureSettings? _hostCapture;
  int _lastSendAt = 0;
  // ── 右上角收纳工具条（拍摄设置快捷入口）───────────────────────────────
  // 闪光灯 + 前后置 + 上传画质三个圆钮默认收进一个触发钮；点开后向左
  // 水平展开。再点触发钮 / 点画面 / 按快门 / 离开页面 / 5 秒无操作收起。
  bool _toolDockOpen = false;
  Timer? _toolDockTimer;

  CameraSocket? _socket;
  /// 后台活动关闭时退后台会主动关闭 socket（契约 #4）；记下来以便 resumed
  /// 时只重连"被我们关掉的那次"，不影响正常的断线重连逻辑。
  bool _socketClosedForBackground = false;
  LensLinkState _link = LensLinkState.disconnected;
  StreamSubscription? _cmdSub;
  // R3-01: socket.states 的订阅必须可取消 — 不存引用则 rebind/dispose 后
  // 旧订阅随关闭中的 socket 悬挂泄漏（_cmdSub 同模式，cancel 点两处对齐）。
  StreamSubscription? _stateSub;
  DateTime _lastFramePushed = DateTime.now();
  final _encoder = PreviewEncoder();
  // real per-second fps (window counter reset every second — the old
  // cumulative counter kept growing across reconnects and looked absurd)
  int _fpsWindowFrames = 0;
  int _currentFps = 0;
  Timer? _fpsTimer;
  // physical (sensor) orientation — independent of the system auto-rotate
  // setting, so rotation sent to the PC follows how the phone is held.
  bool _physLandscape = false;
  bool _physLeanLeft = false; // ax > 0 when held rotated-left
  StreamSubscription? _accelSub;
  // ── pipeline diagnostics (reported every second to logcat + top strip) ──
  int _camFrames = 0; // camera stream callbacks fired
  int _busyDrops = 0; // frames rejected because an encode was in flight
  int _snapNulls = 0; // copyYuv420 returned null
  int _gapDrops = 0; // frames dropped by the fps throttle

  // ── idle auto camera-off (heat management) ────────────────────────────────
  // After store.cameraIdleTimeoutMin without a capture the camera AND the
  // preview stream are shut down. Every passive re-open path (didPopNext /
  // app resume / crop-screen return) must honour the shutdown — only an
  // explicit shutter / 启动预览 / 设为主机 tap re-opens the camera.
  Timer? _idleTimer;
  DateTime _lastCamActivity = DateTime.now();
  bool _autoClosed = false;
  /// Who parked the camera: the idle timer (default) or the host's
  /// camera_idle request — the black veil says the right thing.
  bool _closedByHost = false;

  PairedServer? get _server => widget.store.server;

  /// The server the CURRENT socket was built from. Pairing a new receiver
  /// from the settings page reuses this phone's deviceId, so server.id — and
  /// with it this screen's ValueKey — stays the same and the widget never
  /// rebuilds; the socket would keep redialing the OLD receiver forever.
  /// didUpdateWidget diffs against this snapshot to catch that switch.
  PairedServer? _boundServer;
  /// 建 socket 时的「仅 P2P 直连」取值：设置页切换后 didUpdateWidget 据此重绑。
  bool _boundP2pOnly = true;
  /// 当前链路因「仅 P2P 直连」被电脑端以 4009 断开（经中继转发）。
  bool _relayBlocked = false;

  @override
  void didUpdateWidget(ViewfinderScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    final s = _server;
    final b = _boundServer;
    if (s == null || b == null) return;
    if (s.host == b.host &&
        s.port == b.port &&
        s.deviceId == b.deviceId &&
        s.token == b.token &&
        s.scheme == b.scheme &&
        s.transport == b.transport &&
        _boundP2pOnly == globalP2pOnly) {
      return;
    }
    // same rebind sequence as _autoSelectAvailable / the re-pair button
    _socket?.close();
    _socket = null;
    _connectSocket();
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // cache the App version once for the hello handshake (cross-end hint);
    // the socket re-announces (app_info) the moment this lands — the very
    // first announce on a cold start may miss it
    () async {
      try {
        final p = await PackageInfo.fromPlatform();
        _appVersion = p.version;
        _socket?.updateAppVersion(p.version);
      } catch (_) {}
    }();
    // Cold-start open. This State can also be (re)created while the user is on
    // another tab (pairing a different receiver rebuilds it under the settings
    // tab), so gate the very first open too — requirement #2 applies to it.
    if (_viewfinderVisible) _initCamera();
    _connectSocket();
    _initOrientation();
    _idleTimer = Timer.periodic(const Duration(seconds: 10), (_) => _idleCheck());
    // camera re-open gating is tab-aware: coming back from another tab must
    // restore the camera (a covering route may have released it), but the
    // re-open itself is deferred to exactly that moment
    homeTab.addListener(_onHomeTabChanged);
    // back-key → "move task to background" (main.dart PopScope): suspend the
    // camera the moment the intent is known instead of waiting for the late
    // AppLifecycleState.paused signal (requirement #2)
    cameraSuspendRequests.addListener(_onCameraSuspendRequested);
  }

  void _onCameraSuspendRequested() {
    if (!mounted) return;
    _suspendCamera();
  }

  /// IndexedStack fires no route/lifecycle events on tab switches, so this
  /// listener is the only "viewfinder became visible again" signal. Reopens
  /// the camera only if it isn't already up; `_autoClosed` (idle shutdown)
  /// still requires an explicit shutter/preview tap.
  void _onHomeTabChanged() {
    if (!mounted) return;
    if (homeTab.value == 0) {
      // a covering route (crop / settings subpage / ...) is still up: the pop
      // handler reopens the camera, doing it now would fight the transition
      if (_routeCovered) return;
      if (cameraReadyCheck) {
        // Back on an already-open camera (e.g. a remote shutter woke it while
        // we were on another tab): restart the preview stream the suspend
        // turned off — nothing else re-arms it on this path.
        if (!_streaming && !_hostPaused && !_userStopped && _server?.isRemote != true) {
          unawaited(_startStream());
        }
        return;
      }
      _scheduleInitCamera();
      return;
    }
    // Leaving the viewfinder for ANY other tab voids an armed work-capture:
    // the handshake is only meaningful for "arm → shutter → bounce back"
    // without leaving in between. The handoff's own bounce-back is safe —
    // _shoot already consumed (nulled) pendingWorkCapture before the callback
    // flips the tab, so this is a no-op on that path. Without this, an armed
    // callback survived the tab switch and silently hijacked the NEXT local
    // shutter into a work draft (never reaching the upload queue).
    pendingWorkCapture.value = null;
    // Requirement #2: NO camera and NO preview stream may survive outside the
    // viewfinder. This is unconditional (the old code only released for the
    // WORK tab and only when the camera was already initialized, which let an
    // in-flight/queued open commit and auto-start streaming behind another
    // tab). _suspendCamera also invalidates the in-flight init via _cameraGen,
    // clears the queued rerun and cancels the reopen timers.
    _suspendCamera();
  }

  /// Track physical device orientation via the accelerometer, so the rotation
  /// sent to the PC (and the shutter bar's 90° flip) follows how the phone is
  /// HELD, not whether the system auto-rotate is on.
  void _initOrientation() {
    try {
      _accelSub = accelerometerEventStream().listen((e) {
        final ax = e.x;
        final ay = e.y;
        // Dead zone: when the phone is near flat (shooting a document on a
        // table) gravity sits on Z and X/Y are close to 0 — deciding "was it
        // landscape?" from that tiny signal would flip back and forth. Only
        // switch when X/Y differ enough; otherwise KEEP the last orientation.
        final diff = ax.abs() - ay.abs();
        if (diff.abs() < 2.0) return;
        final landscape = diff > 0;
        final leanLeft = ax > 0;
        if (landscape != _physLandscape || leanLeft != _physLeanLeft) {
          setState(() {
            _physLandscape = landscape;
            _physLeanLeft = leanLeft;
          });
          // re-announce rotation so the PC-side canvas follows the sensor
          if (_streaming) _announceStream();
        }
      });
    } catch (_) {
      // no sensor/stream → fall back to UI orientation via _streamRotation
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of(context);
    if (route is PageRoute) {
      routeObserver.subscribe(this, route);
      // Resync the covered flag on every dependency change: if a covering
      // route was replaced (pushReplacement never pairs didPopNext with our
      // didPushNext) a stale true would keep the camera parked forever.
      _routeCovered = !route.isCurrent;
    }
  }

  @override
  void didPushNext() {
    // Requirement #2: a covering route means the viewfinder is not visible —
    // the camera + preview stream are parked for as long as it is on top.
    _routeCovered = true;
    _suspendCamera();
  }

  @override
  void didPopNext() {
    // back from a covering route (pair scanner, cropper, …): nudge the socket
    // right away (it may have gone stale behind our back), but reopen the
    // camera ONLY when the viewfinder is actually the visible tab — spinning up
    // CameraX + the preview stream while the user pops back into the SETTINGS
    // tab is invisible work that stuttered the pop transition (the "ghost
    // frame" jank), on fast phones too.
    _routeCovered = false;
    _socket?.kick();
    if (_viewfinderVisible) _scheduleInitCamera();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Requirement #2: the camera + preview stream are torn down the moment the
    // App is not in the foreground — inactive (permission dialog, shade),
    // paused, hidden (multi-window), detached. _suspendCamera is idempotent,
    // so the sequence inactive → paused → hidden is one release, not four.
    if (state == AppLifecycleState.inactive) {
      _suspendCamera();
    } else if (state == AppLifecycleState.paused) {
      _suspendCamera();
      // A6/契约 #4：后台活动关闭时，退后台即断开相机 socket（不再偷偷
      // 保活）；开启时保留连接，只依赖上面的 inactive 释放相机——不在这里
      // 动 _hostPaused/_userStopped，回前台后推流状态机保持原样。
      if (!widget.store.backgroundActivityEnabled) {
        final socket = _socket;
        if (socket != null) {
          socket.close();
          _socket = null;
          _socketClosedForBackground = true;
        }
        // 关闭后的 socket 必须连同订阅一起摘掉：states/commands 两个订阅都
        // 闭在旧 socket 的 StreamController 上，而 close() 只是异步关流——
        // 订阅不取消就会挂到 _connectSocket 换新 socket 为止（中间这段时间
        // 里旧 socket 的收尾事件仍会打进 setState，identity guard 又让它
        // 静默丢弃）。注意：不能顺手 _encoder.stop()——PreviewEncoder 是
        // 一次性生命周期（stop 置 _closed=true 且 _port 是 final），停了
        // 回前台 _connectSocket 再 start() 会静默失效，推流再也起不来。
        // 编码器在相机 release 后自然没有输入帧，空转无害。
        _stateSub?.cancel();
        _stateSub = null;
        _cmdSub?.cancel();
        _cmdSub = null;
        // 全局连接态也要如实置灰：socket.close() 的 disconnected 事件走
        // states 流，而订阅刚被摘掉——不手动写这一笔，设置页的连接指示会
        // 一直停在"已连接"，用户看到的是"关了后台活动却还显示连着"。
        if (globalLink.value != LensLinkState.disconnected) {
          globalLink.value = LensLinkState.disconnected;
        }
      }
    } else if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      // multi-window / task removed: same teardown as paused (idempotent)
      _suspendCamera();
    } else if (state == AppLifecycleState.resumed) {
      // 被后台策略关掉的 socket 在回前台时补建（其余情况交给 socket 自身
      // 的断线重连，不在这里重复 _connectSocket）。
      if (_socketClosedForBackground) {
        _socketClosedForBackground = false;
        _connectSocket();
      }
      // OS-frozen timers may have stalled the retry loop or left a half-open
      // link undetected while we were away — nudge the socket right away
      // instead of waiting out the backoff. The camera only comes back when
      // the viewfinder is actually the visible tab (same gating as
      // didPopNext); returning to the tab later reopens it.
      _socket?.kick();
      if (_viewfinderVisible) _scheduleInitCamera();
    }
  }

  @override
  void didChangeMetrics() {
    // Screen rotated: rebuild the local preview aspect AND re-announce the
    // rotation so the PC-side canvas flips along with the phone (the hello
    // handshake is the only channel that reports orientation).
    if (!mounted) return;
    setState(() {});
    if (_streaming) _announceStream();
  }

  bool _cameraInitBusy = false;
  bool _cameraInitPending = false;
  /// Ownership token of the in-flight init: every real open takes a new one,
  /// and only the owner may clear [_cameraInitBusy] / commit a controller.
  /// The watchdog bumps it to orphan an init that hung past recognition.
  int _cameraInitToken = 0;
  /// When the in-flight init started (watchdog's stuck detector).
  DateTime? _cameraInitStartedAt;
  /// Consecutive failed opens — drives the bounded backoff retry.
  int _cameraOpenAttempts = 0;
  Timer? _cameraOpenRetry;
  /// Coalesces PASSIVE reopens (tab return / route pop / app resume) within
  /// one event-loop turn: the camera is released without awaiting, and a
  /// reopen issued at the same moment would race the Camera2 unbind into
  /// ERROR_CAMERA_IN_USE — the exact hang this screen used to require an App
  /// restart for. The reopen itself no longer waits a fixed delay: the next
  /// open is gated on [_cameraTeardown], i.e. the REAL end of the unbind.
  bool _cameraInitScheduled = false;
  /// Suspend epoch at the time of the last [_scheduleInitCamera]. Read at
  /// FIRE time (not captured) so a later schedule in the same turn wins.
  int _cameraInitScheduledEpoch = 0;
  /// Bumped by every [_suspendCamera]. A passive reopen queued for the next
  /// microtask must not fire once the viewfinder was parked in the meantime —
  /// the old debounce Timer was simply cancelled, but a microtask cannot be,
  /// so the epoch is the cancel signal.
  int _cameraSuspendEpoch = 0;
  // Camera epoch: bumped by every release; an init whose epoch is superseded
  // must dispose its controller instead of assigning it (covers "release ran
  // while initialize() was in flight" — camera under a covering route).
  int _cameraGen = 0;
  Future<void>? _cameraDisposing;
  /// The FULL in-flight teardown (stopImageStream + dispose), recorded the
  /// moment [_releaseCamera] starts. Tracking the whole pipeline (not just
  /// the dispose Future) is what lets a reopen wait for the true end of the
  /// unbind instead of guessing with a fixed delay.
  Future<void>? _cameraTeardown;
  /// Camera hardware inventory, enumerated once per process (a platform
  /// round-trip on every open otherwise). Dropped only on a REAL inventory
  /// failure — enumeration threw / cameraNotFound / lens switch failed.
  List<CameraDescription>? _availableCamerasCache;
  // ── viewfinder visibility (requirement #2) ────────────────────────────────
  // The camera must be CLOSED and the preview stream stopped whenever the
  // user is not looking at the viewfinder: another tab, a covering PageRoute
  // (crop / settings subpage / upload queue / pairing), or the App in the
  // background. These two flags plus [homeTab] are the single source of truth
  // every (re)open path is gated on — see [_suspendCamera].
  /// True while a covering PageRoute (pushed by us or from the home shell) is
  /// on top: RouteAware didPushNext/didPopNext flip it.
  bool _routeCovered = false;
  /// Whether the requests queued behind the init busy-lock include an EXPLICIT
  /// open (shutter / 启动预览 / host resume). Passive requests are dropped when
  /// the viewfinder is not visible; explicit ones must survive a tab switch.
  bool _cameraInitPendingExplicit = false;
  /// takePicture is in flight — disposing the controller right now would kill
  /// the photo, so a suspend request is deferred until the capture settles.
  bool _capturingPhoto = false;
  /// A suspend request arrived mid-capture: release as soon as the shot ends.
  bool _releaseWhenShootEnds = false;
  /// Hard bound on the deferred release (a hung takePicture must not keep the
  /// camera + stream alive forever).
  Timer? _releaseFallback;

  /// The camera may only be up while ALL of these hold. Passive (re)opens and
  /// the watchdog consult this before doing any work.
  bool get _viewfinderVisible => mounted && homeTab.value == 0 && !_routeCovered;
  /// Bounds on EVERY camera-platform await. The Camera2 plugin can leave
  /// these Futures pending FOREVER: on a failed open (camera in use,
  /// disconnected, configure failed) the native side sends only an ERROR
  /// event, while `CameraController.initialize()` waits for the INITIALIZED
  /// event that never arrives (camera 0.11.4 camera_controller.dart:371).
  /// `dispose()` then awaits that same future (:918), so one unbounded await
  /// here poisons `_cameraInitBusy` and the viewfinder spins forever with no
  /// error and no retry — the only escape was killing the App.
  static const _availableCamerasTimeout = Duration(seconds: 4);
  static const _cameraInitTimeout = Duration(seconds: 6);
  static const _cameraStreamRestoreTimeout = Duration(seconds: 3);
  static const _cameraStopStreamTimeout = Duration(seconds: 1);
  static const _cameraDisposeTimeout = Duration(seconds: 2);
  /// Bound on awaiting an already-in-flight release before an open (its own
  /// worst case is stop 1s + dispose 2s = 3s).
  static const _cameraTeardownTimeout = Duration(seconds: 3);
  // 20s = the worst-case total of the bounded waits above before commit
  // (teardown 3s + availableCameras 4s + initialize 6s + stream restore 3s)
  // plus margin, so the watchdog only fires on a really unexpected hang.
  static const _cameraInitStuckAfter = Duration(seconds: 20);
  /// True when the stream delivers plugin-encoded JPEG frames directly
  /// (color-correct by construction — no hand-rolled YUV assembly).
  bool _jpegStreamMode = false;

  Future<void> _initCamera({bool passive = false}) async {
    // R3-03: delayed retries / queued microtasks can land after unmount —
    // never open the camera (or setState) from a disposed State.
    if (!mounted) return;
    // Requirement #2: a PASSIVE reopen (tab return, route pop, app resume,
    // watchdog, retry) may only run while the viewfinder is actually visible.
    // Explicit opens (shutter / 启动预览 / host resume / remote shutter) skip
    // this gate — a remote shutter is allowed to wake the camera from any tab.
    if (passive && !_viewfinderVisible) return;
    // Idle auto-off fired earlier: every PASSIVE path lands here (crop-screen
    // return, app foreground, tab return) and must NOT re-open the camera.
    // Only the explicit user taps clear _autoClosed first.
    if (_autoClosed) return;
    if (_cameraInitBusy) {
      // re-run after the in-flight one settles; remember whether ANY queued
      // request was explicit — a passive rerun must not resurrect the camera
      // after the user left the viewfinder, an explicit one must.
      _cameraInitPending = true;
      _cameraInitPendingExplicit = _cameraInitPendingExplicit || !passive;
      return;
    }
    final token = ++_cameraInitToken;
    _cameraInitBusy = true;
    _cameraInitStartedAt = DateTime.now();
    _cameraOpenRetry?.cancel();
    _cameraOpenRetry = null;
    // a new attempt supersedes whatever error the last one surfaced — the
    // spinner is the honest state while this open is in flight
    if (_cameraError != null) setState(() => _cameraError = null);
    try {
      // Let any release already in flight — including one _suspendCamera just
      // started — finish BEFORE opening the next controller: a parallel
      // open/close raises CAMERA_IN_USE, whose error-only report leaves
      // initialize() pending forever. Await the REAL teardown Future (stop +
      // dispose, recorded from the moment the release started) instead of a
      // fixed guess at its duration. That teardown can itself be the hung one
      // (the plugin awaits the same initialize future), so bound the wait and
      // then DROP the reference: keeping a poisoned future would block every
      // later open for the rest of the page's life.
      final teardown = _cameraTeardown;
      if (teardown != null) {
        try {
          await teardown.timeout(_cameraTeardownTimeout);
        } catch (_) {}
        if (identical(_cameraTeardown, teardown)) _cameraTeardown = null;
      }
      await _releaseCamera();
      if (!mounted || token != _cameraInitToken) return;
      final gen = _cameraGen;
      try {
        final cameras = await _availableCamerasCached();
        // cache the directions for the toggle's visibility + the host lens
        // query; prefer the user/host-chosen direction, fall back to anything
        final dirs = cameras.map((c) => c.lensDirection).toSet();
        final preferred = cameras.firstWhere(
          (c) => c.lensDirection == _lensPref,
          orElse: () => cameras.firstWhere(
            (c) => c.lensDirection == CameraLensDirection.back,
            orElse: () => cameras.first,
          ),
        );
        if (mounted) setState(() => _availableDirections = dirs);
        // NOTE: ImageFormatGroup.jpeg initializes but never delivers a single
        // frame on this device family (measured: cam=0 forever), so we stay
        // on yuv420 and assemble ourselves — chroma order is settled from the
        // logged plane census, not guesses.
        // 1.3.7 录像：默认摄影档 high；录像时由 _cameraPresetOverride 切到
        // 视频画质档，码率随当前视频画质设置（360P 1.5 / 720P 4 / 1080P 8 Mbps）。
        final preset = _cameraPresetOverride ?? ResolutionPreset.high;
        final controller = CameraController(
          preferred,
          preset,
          enableAudio: false,
          imageFormatGroup: ImageFormatGroup.yuv420,
          videoBitrate: videoBitrateFor(widget.store.videoQuality),
        );
        // Bounded open + error-event check. The Camera2 plugin reports a
        // failed open (camera in use / disconnected / configure failed) as an
        // ERROR event only, while initialize() waits for the INITIALIZED
        // event — so it can hang forever without throwing. Never let that
        // reach the caller unguarded.
        try {
          await controller.initialize().timeout(_cameraInitTimeout);
        } on TimeoutException {
          _abandonController(controller);
          throw CameraException('CameraInitTimeout', '相机打开超时(可能被其他应用占用)');
        } catch (_) {
          _abandonController(controller);
          rethrow;
        }
        final initError = controller.value.errorDescription;
        if (initError != null) {
          // errorDescription can land around the same time initialize()
          // returns — a controller carrying it is unusable.
          _abandonController(controller);
          throw CameraException('CameraInitError', initError);
        }
        final jpeg = false;
        if (!mounted || gen != _cameraGen) {
          _abandonController(controller);
          return;
        }
        // Requirement #2: the user left the viewfinder while initialize() was
        // in flight — never commit (a committed controller would keep the
        // camera bound behind another tab) and never start streaming.
        if (passive && !_viewfinderVisible) {
          _abandonController(controller);
          return;
        }
        // Commit the controller BEFORE touching the stream or zoom/flash: the
        // local preview only needs the controller, so a failed stream restore
        // must not leave the viewfinder blank while the camera is actually up.
        setState(() {
          _camera = controller;
          _cameraReady = true;
          _activePreset = preset;
          _cameraError = null;
          _jpegStreamMode = jpeg;
          _cameraOpenAttempts = 0; // a successful open heals the backoff
        });
        debugPrint('[lens-mate] camera stream mode: yuv420(hand-assembled) — jpeg stream delivers no frames on this device');
        _touchCamera(); // camera (re)opened = idle clock restarts
        // resume the preview stream if it was live before the camera went
        // away. A host-paused phone must NOT resume by itself (multi-device
        // rule) — and its stale _streaming=true must be cleared, or the
        // later resume_preview's _startStream would bail as "already on".
        if (_streaming && !_hostPaused) {
          try {
            await controller
                .startImageStream(_onCameraImage)
                .timeout(_cameraStreamRestoreTimeout);
          } catch (e) {
            debugPrint('[lens-mate] preview stream restore failed: $e');
            if (mounted) setState(() => _streaming = false);
          }
          // the stream start is a real async gap — re-check that neither a
          // release (gen bump) nor an idle shutdown happened meanwhile, or a
          // backgrounded phone would end up "ready" under the black veil
          if (!mounted || gen != _cameraGen || _autoClosed) {
            await _releaseCamera();
            return;
          }
        } else if (_streaming) {
          if (mounted) setState(() => _streaming = false);
        }
        // zoom range is per-device AND per-session: re-read after every open
        // (re-applies the remembered ratio so release/init cycles keep zoom)
        await _applyZoomAfterInit(controller).timeout(_cameraDisposeTimeout, onTimeout: () {});
        await _applyFlash(controller).timeout(_cameraDisposeTimeout, onTimeout: () {});
        // Requirement #2: last gate before the auto-start below. A passive
        // open that found the viewfinder already hidden (user switched tabs
        // during the awaits above) is rolled back completely — no camera, no
        // stream. An explicit open (remote shutter) is allowed to proceed.
        if (passive && !_viewfinderVisible) {
          await _releaseCamera();
          return;
        }
        // preview streaming defaults ON — it's a framing aid, not a video
        // upload; users turn it off explicitly when they want to.
        // A host-paused phone must NOT resume by itself (multi-device rule),
        // and neither may a user-stopped one: returning from the cropper or
        // the app foreground used to silently re-open the stream here.
        // Requirement #2: never start pushing frames off the viewfinder — an
        // explicit remote-shutter open is allowed to wake the camera, but the
        // preview stream only resumes when the user is actually looking at it
        // (_onHomeTabChanged restarts it on tab return).
        if (!_streaming &&
            !_hostPaused &&
            !_userStopped &&
            _viewfinderVisible &&
            _server?.isRemote != true) {
          _toggleStream();
        }
      } catch (e) {
        debugPrint('[lens-mate] camera init failed: $e');
        // A missing/broken inventory is the one failure that makes the cached
        // list harmful — drop it so the retry re-enumerates. Plain open
        // failures (timeout / in use) keep the cache: the hardware is still
        // what it was.
        if (e is CameraException && e.code == 'cameraNotFound') {
          _availableCamerasCache = null;
        }
        if (!mounted) return;
        // Left the viewfinder mid-open: the failure is our own teardown racing
        // the open, not a device problem — never count it or paint an error.
        if (passive && !_viewfinderVisible) return;
        _cameraOpenAttempts++;
        final givingUp = _cameraOpenAttempts >= 3;
        setState(() => _cameraError = givingUp
            ? '相机初始化失败,请检查相机权限未被占用后重试'
            : '相机暂时无响应,正在重新打开…');
        // Bounded backoff self-heal. The common cause is a release→reopen
        // race (the previous CameraDevice was not fully released yet), which
        // usually clears within a second or two. After the third failure stop
        // looping and let the error UI's 重试 button take over.
        if (!givingUp &&
            !_autoClosed &&
            !_userStopped &&
            _viewfinderVisible &&
            WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
          final delayMs = _cameraOpenAttempts == 1 ? 300 : 800;
          _cameraOpenRetry?.cancel();
          _cameraOpenRetry = Timer(Duration(milliseconds: delayMs), () {
            if (mounted && !cameraReadyCheck && !_autoClosed && _viewfinderVisible) {
              _initCamera(passive: true);
            }
          });
        }
      }
    } finally {
      // Only the CURRENT attempt owns the busy flag / queued rerun — a
      // superseded (watchdog-orphaned) init must not clobber its successor.
      if (token == _cameraInitToken) {
        _cameraInitBusy = false;
        _cameraInitStartedAt = null;
        if (_cameraInitPending) {
          _cameraInitPending = false;
          final explicit = _cameraInitPendingExplicit;
          _cameraInitPendingExplicit = false;
          // R3-03: the microtask runs after this frame — an unmounted State
          // must not re-enter _initCamera (its setState would throw).
          // Requirement #2: a PASSIVE queued rerun (retry/tab return/watchdog)
          // is dropped once the viewfinder is hidden — only an explicit queued
          // request (shutter / host resume) is allowed to reopen off-tab.
          if (mounted && (explicit || _viewfinderVisible)) {
            scheduleMicrotask(() => _initCamera(passive: !explicit));
          }
        }
      }
    }
  }

  /// `availableCameras()` behind a process-lifetime cache. Enumeration is a
  /// platform round-trip paid on EVERY open; the camera inventory does not
  /// change within this app's scenarios. The cache is dropped only on a REAL
  /// inventory failure: a thrown enumeration (camera service down / permission
  /// pulled) or an empty list (cameraNotFound). A normal failed *initialize*
  /// keeps it — the hardware list is still valid then.
  Future<List<CameraDescription>> _availableCamerasCached() async {
    final cached = _availableCamerasCache;
    if (cached != null && cached.isNotEmpty) return cached;
    try {
      final cameras = await availableCameras().timeout(_availableCamerasTimeout);
      if (cameras.isEmpty) {
        throw CameraException('cameraNotFound', '未找到可用的摄像头');
      }
      _availableCamerasCache = cameras;
      return cameras;
    } catch (_) {
      // Never keep serving an inventory we could not obtain.
      _availableCamerasCache = null;
      rethrow;
    }
  }

  /// Drop a controller we never committed. Its [CameraController.dispose]
  /// awaits the plugin's initialize future — exactly the future that may be
  /// pending forever — so awaiting it here would hang the caller a SECOND
  /// time. Fire-and-forget only; the next controller creation closes the
  /// native camera anyway (CameraApiImpl.create() calls camera.close()).
  void _abandonController(CameraController c) {
    unawaited(c.dispose().timeout(const Duration(seconds: 5)).catchError((_) {}));
  }

  /// Dispose the controller (stops any image stream); `_streaming` survives
  /// as the desired state and is restored by the next [_initCamera].
  ///
  /// The returned Future covers the WHOLE teardown (stop + dispose). The raw
  /// Future is recorded in [_cameraTeardown] synchronously at call time, so a
  /// caller that releases fire-and-forget still lets the next open await the
  /// real end of the unbind rather than a fixed delay.
  Future<void> _releaseCamera() {
    final teardown = _releaseCameraImpl();
    _cameraTeardown = teardown;
    return teardown.whenComplete(() {
      if (identical(_cameraTeardown, teardown)) _cameraTeardown = null;
    });
  }

  Future<void> _releaseCameraImpl() async {
    _cameraGen++;
    final cam = _camera;
    _camera = null;
    // 防御：录制中释放相机（非 _stopRecording 收尾的路径，如 dispose/挂起竞态）
    // ——先停掉 MediaRecorder 再 dispose，避免未收尾的录制器随相机释放抛异常；
    // 该文件丢弃（草稿目录残留由 cache_gc 清理）。
    if (_recording) {
      _recording = false;
      _recordingBusy = false;
      _holdingShutter = false;
      _recordingStartedAt = null;
      _recordingElapsed = Duration.zero;
      _releaseWhenRecordingEnds = false;
      _recordingTicker?.cancel();
      _recordingTicker = null;
      try {
        await cam?.stopVideoRecording().timeout(const Duration(seconds: 3));
      } catch (_) {}
    }
    if (mounted) {
      setState(() {
        _cameraReady = false;
        // the zoom range died with the controller: keep it around and the
        // next session's first zoom command clamps against a stale range
        _zoomMin = null;
      });
    }
    if (cam == null) return;
    // Stop the frame pump FIRST and with a bound: Camera2's stop/start share
    // one stream slot, and an overlapping pair can cancel the NEW controller's
    // subscription (flutter/flutter#114862 — isStreamingImages stays true with
    // no frames). Best-effort: a tainted session must never block the release.
    try {
      await cam.stopImageStream().timeout(_cameraStopStreamTimeout);
    } catch (_) {}
    final f = cam.dispose();
    _cameraDisposing = f;
    try {
      await f.timeout(_cameraDisposeTimeout);
    } catch (_) {
      // pending forever on a poisoned initialize future — the reference is
      // dropped below so it cannot block the next open (see _initCamera)
    } finally {
      if (identical(_cameraDisposing, f)) _cameraDisposing = null;
    }
  }

  /// Requirement #2: leaving the viewfinder for ANY reason (tab switch,
  /// covering route, background, back-to-launcher) parks the camera and stops
  /// the preview. This is the ONLY suspend entry point — every trigger
  /// (homeTab listener / RouteAware / AppLifecycle / back-key) funnels here.
  ///
  /// What it deliberately does NOT do:
  ///  * touch [_cameraInitToken] / [_cameraInitBusy] — bumping the token here
  ///    would leave the busy lock owned by nobody and the page could only be
  ///    rescued by the 20s watchdog. An in-flight init is orphaned by
  ///    [_releaseCamera]'s `_cameraGen++` instead (checked before commit).
  ///  * call [_stopStream] before [_releaseCamera] — the release already
  ///    stopImageStream()s; a second stop on the same stream slot is the
  ///    known Camera2 race (flutter/flutter#114862).
  ///  * clear [_userStopped] / [_hostPaused] — those are user/host intent and
  ///    survive a tab switch untouched.
  void _suspendCamera() {
    _closeToolDock();
    _cameraSuspendEpoch++; // cancels a reopen queued for the next microtask
    _cameraOpenRetry?.cancel();
    _cameraOpenRetry = null;
    _cameraInitPending = false;
    _cameraInitPendingExplicit = false;
    // Frames stop being encoded/pushed immediately (_onCameraImage bails on
    // !_streaming), whatever happens to the controller below.
    if (_streaming && mounted) setState(() => _streaming = false);
    // 录像中挂起（切 tab / 盖路由 / 退后台）：不能直接把相机 dispose 掉——
    // 先停录（停录→入队→恢复相机），停录收尾时 _finishRecordingState 发现
    // _releaseWhenRecordingEnds 且已不可见再释放相机；12s 兜底防停录挂死。
    if (_recording) {
      _holdingShutter = false;
      _releaseWhenRecordingEnds = true;
      _releaseFallback?.cancel();
      _releaseFallback = Timer(const Duration(seconds: 12), () {
        _releaseFallback = null;
        if (!_releaseWhenRecordingEnds) return;
        _releaseWhenRecordingEnds = false;
        _recording = false;
        _recordingBusy = false;
        _holdingShutter = false;
        _recordingTicker?.cancel();
        _recordingTicker = null;
        unawaited(_releaseCamera());
      });
      unawaited(_stopRecording());
      return;
    }
    if (_capturingPhoto) {
      // A shot is in flight: disposing now would fail takePicture. Defer to
      // _shoot's finally (bounded by _releaseFallback in case it never lands).
      _releaseWhenShootEnds = true;
      _releaseFallback?.cancel();
      _releaseFallback = Timer(const Duration(seconds: 3), () {
        _releaseFallback = null;
        if (!_releaseWhenShootEnds) return;
        _capturingPhoto = false; // a 3s takePicture is unrecoverable anyway
        _finishDeferredRelease();
      });
      return;
    }
    // No capture in flight: any earlier deferred request is superseded by
    // this (stronger) one — the immediate release below covers it.
    _releaseWhenShootEnds = false;
    _releaseFallback?.cancel();
    _releaseFallback = null;
    // Fire-and-forget, but the Future is captured synchronously inside
    // _releaseCamera: a reopen queued this very turn awaits the real teardown.
    unawaited(_releaseCamera());
  }

  /// Settles a suspend that arrived while a photo was being taken. Called from
  /// [_shoot]'s finally; reopens nothing — if the user came back before the
  /// capture ended, the camera simply stays up and the stream resumes.
  void _finishDeferredRelease() {
    if (!_releaseWhenShootEnds) return;
    _releaseFallback?.cancel();
    _releaseFallback = null;
    if (_capturingPhoto) return; // a newer capture still owns the controller
    _releaseWhenShootEnds = false;
    if (_viewfinderVisible) {
      // Back on the viewfinder before the shot finished: the suspend no
      // longer applies. Restore the stream this suspend turned off.
      if (!_streaming && cameraReadyCheck && !_hostPaused && !_userStopped && _server?.isRemote != true) {
        unawaited(_startStream());
      }
      return;
    }
    unawaited(_releaseCamera());
  }

  /// Passive reopen, coalesced within the current event-loop turn. Leaving the
  /// viewfinder releases the camera fire-and-forget; reopening immediately
  /// would race the Camera2 unbind into ERROR_CAMERA_IN_USE, whose error-only
  /// report makes initialize() hang forever. The old fixed 350 ms timer kept
  /// the camera idle well past a teardown that had already settled (and could
  /// still expire mid-unbind). Now the reopen is queued for the next microtask
  /// and [_initCamera] awaits the REAL [_cameraTeardown] before opening; the
  /// queued flag collapses bursts of tab flips / route pops into one open.
  /// Explicit actions (shutter / 启动预览 / host resume) still call
  /// [_initCamera] directly.
  void _scheduleInitCamera() {
    if (!mounted) return;
    // Latest request wins: a second schedule in the same turn may follow a
    // suspend, so record the epoch it was issued at and let the queued
    // microtask read it at fire time.
    _cameraInitScheduledEpoch = _cameraSuspendEpoch;
    if (_cameraInitScheduled) return;
    _cameraInitScheduled = true;
    // The old debounce Timer doubled as the "a suspend cancels the queued
    // reopen" latch (it was cancelled in _suspendCamera). A microtask cannot
    // be cancelled, so compare the suspend epoch instead: _suspendCamera bumps
    // it synchronously on every path, including the deferred-release one.
    scheduleMicrotask(() {
      _cameraInitScheduled = false;
      // re-check visibility AND the suspend epoch at FIRE time: the user may
      // have left meanwhile (requirement #2)
      if (mounted && _cameraInitScheduledEpoch == _cameraSuspendEpoch && _viewfinderVisible) {
        _initCamera(passive: true);
      }
    });
  }

  /// Safety net for any camera await we could not bound: if the link is up
  /// and the camera never becomes ready, an init that has been "busy" for
  /// [_cameraInitStuckAfter] is force-orphaned and restarted. Without this,
  /// one unexpected hang reproduces the exact bug that required killing the
  /// App (permanent spinner, every retry swallowed by the busy lock).
  void _cameraWatchdog() {
    if (!mounted || _autoClosed || cameraReadyCheck) return;
    if (_link != LensLinkState.connected) return;
    if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) return;
    if (!_cameraInitBusy) return;
    final started = _cameraInitStartedAt;
    if (started == null || DateTime.now().difference(started) < _cameraInitStuckAfter) {
      return;
    }
    debugPrint('[lens-mate] camera init stuck >${_cameraInitStuckAfter.inSeconds}s — force restart');
    // Orphan the in-flight attempt: it may never return, and if it ever does
    // its token is stale, so it can neither commit a controller nor clear the
    // busy flag of the attempt that replaced it.
    _cameraInitToken++;
    _cameraInitBusy = false;
    _cameraInitPending = false;
    _cameraInitStartedAt = null;
    _cameraGen++;
    // Requirement #2: off the viewfinder there is nothing to heal TOWARD — the
    // orphan above is enough (it frees the busy lock so the next tab return
    // can open). Reopening here would resurrect the camera behind a tab.
    if (!_viewfinderVisible) return;
    _initCamera(passive: true);
  }

  // ── idle auto-off ──────────────────────────────────────────────────────────

  void _touchCamera() => _lastCamActivity = DateTime.now();

  /// Every 10s: shut the camera down after N idle minutes (no capture).
  Future<void> _idleCheck() async {
    if (!mounted || _autoClosed || !cameraReadyCheck) return;
    if (_recording) return; // 录制中不触发空闲自动关机
    final min = widget.store.cameraIdleTimeoutMin;
    if (min <= 0) return; // 不自动关闭
    if (DateTime.now().difference(_lastCamActivity).inMinutes < min) return;
    await _autoCloseCamera();
  }

  /// Heat/Power valve: kill the camera AND the preview stream, black out the
  /// viewfinder with a notice. `_userStopped` is set too so the existing
  /// auto-stream gate in [_initCamera] also stays shut for passive paths.
  Future<void> _autoCloseCamera({bool byHost = false}) async {
    _autoClosed = true;
    _closedByHost = byHost;
    _userStopped = true;
    await _stopStream();
    await _releaseCamera();
    debugPrint('[lens-mate] idle ${widget.store.cameraIdleTimeoutMin}min → camera auto-closed${byHost ? ' (host requested)' : ''}');
    if (mounted) setState(() {});
  }

  /// Explicit user intent (shutter / 启动预览 / 设为主机): the ONLY way out of
  /// the idle shutdown, and the generic "camera is down, bring it back" path
  /// (e.g. released under a covering route while another tab was showing —
  /// a remote shutter must self-heal that). Re-opens the camera, then the
  /// caller proceeds.
  Future<bool> _reviveFromAutoClose() async {
    // Another init may be mid-flight (passive re-open race). Wait a BOUNDED
    // moment for the common case; a stuck init must not swallow the tap —
    // the watchdog force-restarts it, and we surface a real error below
    // instead of returning false silently.
    for (var i = 0; i < 20 && _cameraInitBusy; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    final wasAutoClosed = _autoClosed;
    if (_autoClosed) {
      _autoClosed = false;
      _closedByHost = false;
      if (mounted) setState(() {});
    }
    if (!cameraReadyCheck && !_cameraInitBusy) {
      await _initCamera(); // _userStopped still true → no auto stream here
      _touchCamera();
    }
    if (!cameraReadyCheck && mounted) {
      // Still opening/initialising: the 2s wait above is only a bound, not the
      // real duration. The spinner (with its 相机启动中… caption) is the honest
      // state — writing _cameraError here used to hide the whole shutter bar
      // behind a false "相机暂时无法打开" veil while the camera was in fact
      // coming up fine. A REAL failure is surfaced by _initCamera's own catch.
      if (_cameraInitBusy) return false;
      // Never strand the user on a silent spinner: revive failed. An
      // idle-parked camera keeps its black veil (truthful, and the veil says
      // how to retry); anything else gets the error UI + its 重试 button.
      setState(() {
        if (wasAutoClosed && !_cameraInitBusy) {
          _autoClosed = true;
          _closedByHost = false;
        } else {
          _cameraError ??= '相机暂时无法打开,请点重试或稍后再试';
        }
      });
    }
    return cameraReadyCheck;
  }

  bool _authProbeDone = false; // one 401 probe per link lifetime
  bool _authFailed = false; // receiver no longer knows our token
  /// One port-fallback scan per link lifetime (cleared when the link comes
  /// back): disconnected events fire on every backoff attempt, and a
  /// 10-port sweep per event would be both slow and noisy.
  bool _portScanDone = false;
  /// Announced in every hello (cross-end version hint). Resolved async at
  /// startup — an early hello may go out without it; the next announce carries it.
  String? _appVersion;

  void _connectSocket() {
    final s = _server;
    if (s == null) return;
    _authProbeDone = false;
    _authFailed = false;
    _socketClosedForBackground = false;
    final p2pQuery = globalP2pOnly ? '&p2pOnly=1' : '';
    final socket = CameraSocket(
      '${s.wsBase}/ws/camera?deviceId=${s.deviceId}&token=${s.token}$p2pQuery',
      appVersion: _appVersion,
    );
    _socket = socket;
    _boundP2pOnly = globalP2pOnly;
    _relayBlocked = socket.relayBlocked.value;
    socket.relayBlocked.addListener(() {
      if (!identical(socket, _socket)) return;
      if (mounted && _relayBlocked != socket.relayBlocked.value) {
        setState(() => _relayBlocked = socket.relayBlocked.value);
      }
    });
    // cancel the PREVIOUS socket's states subscription before taking the new
    // one (same leak pattern the _cmdSub cancel below covers)
    _stateSub?.cancel();
    _stateSub = socket.states.listen((st) {
      // identity guard: a rebind (new pairing / autoSelect) closes the OLD
      // socket, whose late `disconnected` event must not paint the NEW link's
      // UI red or trigger autoSelect cascades — without this the header stuck
      // at "未连接" until the link physically dropped once
      if (!identical(socket, _socket)) return;
      globalLink.value = st; // share with settings list
      if (mounted) setState(() => _link = st);
      if (st == LensLinkState.connected) {
        _reconnectStreak = 0;
        _authProbeDone = false;
        _authFailed = false;
        _portScanDone = false; // a fresh link may need a fresh scan again
        UploadQueue.instance.kick(); // network is back — flush queued shots
        // The stream survived the outage as DESIRED state; the new uplink has
        // no meta yet. Re-announce so the PC-side canvas gets size + rotation
        // immediately (resume_preview alone doesn't carry them).
        if (_streaming && cameraReadyCheck) _announceStream();
        // plain TCP-level reconnects never rebind (no _connectSocket → no
        // refresh): pull the receiver's live preview config again, so a host
        // restarted with a changed config doesn't leave us on stale
        // fps/resolution/quality. Idempotent with the _connectSocket pull.
        final sNow = _server;
        if (sNow != null) _refreshPreviewParams(sNow);
      } else if (st == LensLinkState.disconnected) {
        _reconnectStreak++;
        _maybeProbeAuth();
        // Auto-select when the current receiver drops and autoSelect is on.
        if (widget.store.autoSelect) _autoSelectAvailable();
      }
    });
    socket.onPreviewState = (active) => _onHostPreviewState(active);
    socket.onCameraControl = (type, reqId) => _onHostCameraControl(type, reqId);
    socket.onZoomControl = (factor, step, reqId) => _onHostZoom(factor, step, reqId);
    socket.onLensControl = (lens, reqId) => _onHostLens(lens, reqId);
    socket.onTorchControl = (on, reqId) => _onHostTorch(on, reqId);
    // Host-side capture settings changed (PC panel or a second phone): keep
    // the local mirror current so the sheet opens with the latest values.
    socket.onAppSettings = (composer, folder, saveDir, effective) {
      final st = HostCaptureSettings(
        saveToComposer: composer,
        saveToFolder: folder,
        saveDir: saveDir,
        effectiveSaveDir: effective,
      );
      if (mounted) setState(() => _hostCapture = st);
    };
    // cancel the PREVIOUS socket's subscription before taking the new one:
    // an overwritten-but-live subscription leaks when the old close() stalls
    _cmdSub?.cancel();
    _cmdSub = socket.commands.listen(_onRemoteShutter);
    _encoder.onFrame = (jpeg) {
      _fpsWindowFrames++;
      _socket?.pushFrame(jpeg);
    };
    _encoder.start();
    _fpsTimer?.cancel();
    _fpsTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      // runs on every tab: an init stuck while the user chats in the work tab
      // must heal before they come back
      _cameraWatchdog();
      // IndexedStack keeps this screen alive on every tab: while the
      // viewfinder is NOT the visible tab, skip the per-second whole-screen
      // rebuild and the logcat line entirely (invisible work = jank on the
      // settings/work pages + logcat flood).
      if (homeTab.value != 0) {
        _fpsWindowFrames = 0; // drop the accumulation: the first visible tick shows a real rate
        return;
      }
      setState(() {
        _currentFps = _fpsWindowFrames;
        _fpsWindowFrames = 0;
      });
      debugPrint(
        '[lens-mate] pipe: cam=$_camFrames encoded=$_currentFps busyDrop=$_busyDrops nulls=$_snapNulls gap=$_gapDrops engine=${_encoder.engineLabel} busy=${_encoder.busy} streaming=$_streaming link=${_link.name} err=${_encoder.lastError}',
      );
    });
    // follow the receiver's live preview config (fps/resolution/quality)
    _boundServer = s;
    _refreshPreviewParams(s);
  }

  /// After several failed reconnects, check ONCE whether the receiver still
  /// accepts our token — devices.json resets (reinstall/profile switch)
  /// otherwise leave the app retrying forever with no way out but re-pairing.
  int _reconnectStreak = 0;
  Future<void> _maybeProbeAuth() async {
    if (_authProbeDone || _reconnectStreak < 5) return;
    _authProbeDone = true;
    final s = _server;
    if (s == null) return;
    try {
      await _api.status(s);
      // reachable + authed: the failures were plain network flakiness
    } on LensApiError catch (e) {
      if (e.code == 'AUTH_REQUIRED' && mounted) {
        setState(() => _authFailed = true);
      }
    } catch (_) {
      // network-level failure: keep the generic "not connected" state — but
      // if the receiver's host fell back to another port (EADDRINUSE on the
      // host side), the stored port NEVER heals on its own. Scan the fallback
      // range once for an AUTHED hit and rebind onto it.
      await _rescanPortFallback(s);
    }
  }

  /// Port-fallback rescan (the App half of the host's 8791~8800 EADDRINUSE
  /// fallback): probe the candidate ports with AUTHED /status calls, and on
  /// a hit rebind EVERYTHING onto the new port — store record, camera socket,
  /// work link, upload queue — then tell the user what happened.
  Future<void> _rescanPortFallback(PairedServer s) async {
    // 远程连接（https/remote）不做 8791~8800 局域网端口回扫
    if (s.isRemote || s.scheme != 'http') return;
    if (_portScanDone) return;
    _portScanDone = true;
    final hit = await _api.rescanPort(s);
    if (!mounted || hit == null) return;
    await widget.store.updateServerPort(s.id, hit.port);
    // same rebind sequence as the auto-select path above
    _socket?.close();
    _socket = null;
    _connectSocket();
    // the work link follows the store: attach() diffs host+port+deviceId+token
    // and rebuilds onto the new port (detaching also kills the old socket's
    // backoff loop on the dead port)
    WorkStore.instance.attach(widget.store);
    UploadQueue.instance.kick(); // uploads re-read store.server per attempt
    _toast('电脑端端口已切换为 ${hit.port},已自动重连');
  }

  /// Auto-select an available paired receiver when autoSelect is on and the
  /// current one dropped (network switch, receiver restarted, …). The
  /// candidate probe lives in LensStore (shared with the work page).
  ///
  /// 1.3.7 修复：切网（WiFi→流量）后 EasyTier 重新握手/打洞要几秒到数十秒，
  /// 单次探测会全部落空且不再重试 → 改为窗口内重试（LensStore 并行探测），
  /// 并明确提示「正在寻找」/ 成功 / 失败。
  bool _autoSelecting = false;
  Future<void> _autoSelectAvailable() async {
    if (_autoSelecting) return; // socket retries fire this repeatedly
    if (!widget.store.autoSelect) return;
    final current = widget.store.server;
    if (current == null || widget.store.servers().length < 2) return;
    _autoSelecting = true;
    var notifiedSearching = false;
    try {
      final hit = await widget.store.pickReachableReceiverRetrying(
        _api.reachable,
        isCancelled: () =>
            !mounted ||
            !widget.store.autoSelect ||
            widget.store.server?.id != current.id ||
            _link == LensLinkState.connected,
        onRetryWait: () {
          if (notifiedSearching || !mounted) return;
          notifiedSearching = true;
          _toast('当前电脑不可达,正在自动寻找可用连接…');
        },
      );
      if (!mounted) return;
      if (hit == null) {
        if (widget.store.autoSelect &&
            widget.store.server?.id == current.id &&
            _link != LensLinkState.connected) {
          _toast('自动选择连接: 未找到可用的已配对电脑');
        }
        return;
      }
      await widget.store.setActive(hit.id);
      if (!mounted) return;
      _socket?.close();
      _socket = null;
      _connectSocket(); // rebind to the new receiver
      setState(() {});
      // 「工作(Beta)」长连接跟着换靶——这里的 setState 只重建取景页，
      // WorkScreen 的 didUpdateWidget 看不到；attach 幂等，配置变了才重建
      WorkStore.instance.attach(widget.store);
      _toast('已切换到可用连接: ${hit.name}${hit.typeLabel != null ? ' · ${hit.typeLabel}' : ''}');
    } finally {
      _autoSelecting = false;
    }
  }

  Future<void> _refreshPreviewParams(PairedServer s) async {
    try {
      final st = await _api.status(s);
      // 1.3.7: host 回报这条连接经虚拟网卡进来（EasyTier 等）→ 回填记录标志，
      // 手动输入/历史遗留的 10.x 记录也会显示地球图标 +「远程(虚拟网)」。
      if (st['viaVirtual'] == true && !s.virtualNet) {
        await widget.store.markServerVirtual(s.id);
        if (mounted) setState(() {});
      }
      final pv = st['preview'] as Map<String, dynamic>?;
      if (pv == null || !mounted) return;
      final mw = (pv['maxWidth'] as num?)?.toInt() ?? 854;
      final mh = (pv['maxHeight'] as num?)?.toInt() ?? 480;
      await widget.store.savePreviewParams({
        'maxShort': mw < mh ? mw : mh,
        'maxLong': mw < mh ? mh : mw,
        'fps': (pv['fps'] as num?)?.toInt() ?? 10,
        'quality': (pv['jpegQuality'] as num?)?.toInt() ?? 70,
      });
      if (mounted) setState(() {});
    } catch (_) {
      // keep whatever we already have
    }
  }

  /// 0.5s buzz — 0.2s pause — 0.5s buzz: the "someone over there is using MY
  /// camera" pattern. Best-effort: no vibrator / suppressed by the OS just
  /// skips silently.
  Future<void> _alertBuzz() async {
    try {
      if (await Vibration.hasVibrator() != true) return;
      await Vibration.vibrate(pattern: [0, 500, 200, 500]);
    } catch (_) {}
  }

  /// camera_idle arriving mid-shot must NOT dispose the controller under
  /// takePicture() (the in-flight photo would die): park the request and run
  /// it from the shoot's finally instead.
  bool _pendingHostIdle = false;

  void _onRemoteShutter(CaptureCommand cmd) {
    // Busy FIRST: a declined capture must not buzz/toast the user — the
    // reminder below is for a shot that will actually happen.
    if (_sending) {
      _socket?.reportCapture(cmd.captureId, 'declined', 'busy');
      return;
    }
    // 录像中不接远程快门（MediaRecorder 占用相机，拍照会互相破坏）
    if (_recording || _recordingBusy) {
      _socket?.reportCapture(cmd.captureId, 'declined', _recording ? 'recording' : 'busy');
      return;
    }
    // The phone must speak up whenever someone else drives its camera — the
    // user-fired web-UI shutter and the model's phone_take_photo alike ride
    // this same command. Opt-out lives in Settings (拍照提醒).
    if (widget.store.remoteCaptureAlert) {
      final note = cmd.note?.trim();
      _toast(note == null || note.isEmpty ? '电脑端请求拍照并上传' : '电脑端请求拍照并上传: $note');
      unawaited(_alertBuzz());
    }
    // A remote shutter takes the NORMAL queue path (_shoot keeps remote
    // captures out of the work handoff by design), so an armed work-capture
    // is silently bypassed here — clear it or the banner stays up and
    // hijacks the NEXT local shutter into a work draft.
    pendingWorkCapture.value = null;
    // A remote shutter is still a user action: it must wake the camera from
    // ANY down state — the idle auto-off, or released-under-a-covering-route
    // while the user sits on another tab — exactly like the on-screen shutter.
    if (!cameraReadyCheck) {
      // hold the busy slot through revive + focus-settle: a second capture in
      // that window gets a clean 'busy' decline instead of overtaking this
      // one's delayed shot
      setState(() => _sending = true);
      _reviveFromAutoClose().then((ok) async {
        try {
          if (!ok) {
            _socket?.reportCapture(cmd.captureId, 'failed', 'camera unavailable');
            return;
          }
          // A just-woken camera hasn't converged auto-focus yet — an instant
          // shot comes out blurry. Wait the user-configured settle time first
          // (0 = shoot immediately; Settings → 画面 → 唤醒后对焦等待).
          final delayMs = widget.store.wakeFocusDelayMs;
          if (delayMs > 0) await Future<void>.delayed(Duration(milliseconds: delayMs));
          await _shoot(captureId: cmd.captureId, note: cmd.note);
        } finally {
          if (mounted) setState(() => _sending = false);
          // NOTE: a parked camera_idle is consumed by _shoot's own finally now
          // (every shoot path funnels through it); nothing to do here anymore
        }
      }).catchError((Object e) {
        // A revive that throws must not leave _sending latched — that would
        // silently disable BOTH the local shutter and remote captures until
        // the App is restarted.
        debugPrint('[lens-mate] remote capture revive failed: $e');
        _socket?.reportCapture(cmd.captureId, 'failed', 'camera unavailable');
        if (mounted) setState(() => _sending = false);
      });
      return;
    }
    _shoot(captureId: cmd.captureId, note: cmd.note);
  }

  /// Host-initiated camera parking/waking (model tools phone_camera_pause /
  /// phone_camera_resume). The receipt echoes reqId so the host settles the
  /// right tool call. Resume carries the same authority as an explicit user
  /// tap: clear the idle flag AND restart the stream.
  Future<void> _onHostCameraControl(String type, String? reqId) async {
    if (type == 'camera_idle') {
      if (_recording) {
        // 录制中不关闭相机（MediaRecorder 正在使用），如实回报仍在线
        _socket?.reportCameraState(reqId, 'live');
        return;
      }
      if (_sending) {
        // mid-shot: disposing the controller now would kill the in-flight
        // photo — acknowledge and park; the shoot's finally runs this for real
        _pendingHostIdle = true;
        _socket?.reportCameraState(reqId, 'idle');
        return;
      }
      if (cameraReadyCheck && !_autoClosed) {
        debugPrint('[lens-mate] host requested camera idle');
        // attribution: if the user had ALREADY stopped the preview themselves,
        // the neutral idle wording is more honest than "电脑端已关闭摄像头"
        await _autoCloseCamera(byHost: !_userStopped);
      }
      // a camera that was already parked (idle shutdown OR plain user-stopped
      // preview) reports idle — 'live' is only true while it's actually open
      _socket?.reportCameraState(reqId, cameraReadyCheck && !_autoClosed ? 'live' : 'idle');
      return;
    }
    if (type == 'camera_resume') {
      if (!_viewfinderVisible) {
        // 手机不在取景页：绝不为了电脑端预览在后台开相机。resume 会持续
        // 推流，若放行就回到了"离开取景页相机还开着"的老问题。回 idle，
        // 电脑端显示预览关闭；用户回到取景页后由被动 init 正常恢复。
        debugPrint('[lens-mate] camera resume ignored: viewfinder not visible');
        _socket?.reportCameraState(reqId, 'idle');
        return;
      }
      final wasAutoClosed = _autoClosed;
      // snapshot ALL three: a failed resume must not silently clear the
      // user's explicit stop intent (the stream would auto-resume on the
      // next passive re-open, overriding 启动预览's "stay off" semantics)
      final wasClosedByHost = _closedByHost;
      final wasUserStopped = _userStopped;
      try {
        if (!cameraReadyCheck || _autoClosed) {
          debugPrint('[lens-mate] host requested camera resume');
          _autoClosed = false;
          _closedByHost = false;
          _userStopped = false; // resume owns the same authority as 启动预览
          if (mounted) setState(() {});
          await _initCamera();
          _touchCamera();
          if (cameraReadyCheck && !_streaming && !_hostPaused) {
            await _startStream(); // clears _userStopped on success
          }
        }
        _socket?.reportCameraState(reqId, cameraReadyCheck ? 'live' : 'failed');
      } catch (_) {
        _socket?.reportCameraState(reqId, 'failed');
      } finally {
        // a failed resume (e.g. app backgrounded, Android refuses the camera)
        // must not leave the idle flags cleared while the camera is actually
        // down — roll the full trio back so the veil and the passive-init
        // gates stay truthful
        if (!cameraReadyCheck) {
          _autoClosed = wasAutoClosed;
          _closedByHost = wasClosedByHost;
          _userStopped = wasUserStopped;
          if (mounted) setState(() {});
        }
      }
    }
  }

  /// Host-initiated zoom set/step/query (the model tool phone_camera_zoom;
  /// no args = pure query). Reads and writes the SAME ValueNotifier the
  /// pinch gesture uses, so the pill and the next gesture start from the
  /// model's value — never a second zoom state. A zoom command NEVER revives
  /// a parked camera on its own (that would give an invisible model action a
  /// visible side effect); it just reports "camera off" instead.
  Future<void> _onHostZoom(double? factor, double? step, String? reqId) async {
    final c = _camera;
    final min = _zoomMin;
    final max = _zoomMax;
    if (c == null || !cameraReadyCheck) {
      _socket?.reportZoom(reqId, ok: false, reason: '相机未开启');
      return;
    }
    if (min == null || max == null) {
      // null here means "not read yet" (camera just re-opened, the range
      // probe is still in flight) OR "genuinely no zoom control" — say so
      // without claiming which, the model can retry in a moment
      _socket?.reportZoom(reqId, ok: false, reason: '变焦不可用(设备不支持或相机尚未就绪,可稍后重试)');
      return;
    }
    try {
      var target = _zoom.value;
      if (factor != null) {
        target = factor;
      } else if (step != null) {
        target += step;
      } // neither → pure query, target stays at the current ratio
      // non-finite targets (host/model bug) fall back to the current ratio
      if (!target.isFinite) target = _zoom.value;
      // setZoomLevel THROWS on out-of-range values — clamp BEFORE the call,
      // and await success before publishing so a failed set can't poison the
      // pill or the next gesture's starting point
      final clamped = target.clamp(min, max).toDouble();
      if ((clamped - _zoom.value).abs() >= 0.01) {
        await c.setZoomLevel(clamped);
        _zoom.value = clamped;
      }
      _socket?.reportZoom(reqId, ok: true, factor: _zoom.value, min: min, max: max);
    } catch (_) {
      // controller released mid-await, camera busy, or the set genuinely
      // failed — report and keep the last known-good ratio
      _socket?.reportZoom(reqId, ok: false, reason: '变焦执行失败(相机忙或已释放)');
    }
  }

  /// Host-initiated torch on/off/query (the model tool phone_camera_torch;
  /// no arg = pure query). Shares the SAME `_flash` state the user's flash
  /// button cycles, so the UI badge and the next user tap start from the
  /// model's value. Like zoom, a torch command NEVER revives a parked camera
  /// on its own — the light is only reachable through a live controller, and
  /// an invisible model action must not have that visible side effect.
  /// Caveat carried in the tool description: on devices without torch
  /// hardware (most front lenses) the platform may swallow the failure and
  /// the receipt still reads ok — the honest limit of the camera plugin.
  Future<void> _onHostTorch(bool? on, String? reqId) async {
    final c = _camera;
    if (c == null || !cameraReadyCheck) {
      _socket?.reportTorch(reqId, ok: false, reason: '相机未开启');
      return;
    }
    if (on == null) {
      // pure query: the receipt mirrors what the flash button would show
      _socket?.reportTorch(reqId, ok: true, on: _flash == FlashMode.torch);
      return;
    }
    try {
      // NOT via _applyFlash: that helper swallows all exceptions (its job is
      // best-effort re-apply on revive); the tool receipt needs the real
      // throw, and the badge must only update after a confirmed set
      await c.setFlashMode(on ? FlashMode.torch : FlashMode.off);
      setState(() => _flash = on ? FlashMode.torch : FlashMode.off);
      _touchCamera(); // toggling the light is camera activity
      _socket?.reportTorch(reqId, ok: true, on: on);
    } catch (_) {
      // controller released mid-await or the set genuinely failed — the
      // badge keeps the last known-good mode and the host hears the failure
      _socket?.reportTorch(reqId, ok: false, reason: '手电筒执行失败(相机忙或已释放)');
    }
  }

  /// Re-announce the SENSOR frame shape + rotation to the host (the hello
  /// handshake). Every "the PC needs to know our geometry" moment funnels
  /// here: stream start, orientation change, and ws reconnect.
  void _announceStream() {
    final camera = _camera;
    if (camera == null || !camera.value.isInitialized) return;
    final ps = camera.value.previewSize;
    _socket?.sendHello(
      ps?.width.round() ?? 1280,
      ps?.height.round() ?? 720,
      // report the fps the tier actually runs at, not the raw host baseline
      _previewTierParams[widget.store.previewQuality]?.$4 ??
          widget.store.previewParams['fps'] ??
          10,
      _streamRotation(),
    );
  }

  /// Make THIS phone the active preview/shutter device: tell the host to
  /// switch the PC preview to us (it pauses every other phone), and make sure
  /// our own preview stream is running.
  /// Shutter tap, including from the idle-shutdown black screen. The FIRST
  /// tap after an idle shutdown only wakes the camera (user asked for this:
  /// a blind shot right after revive is a surprise) — the second tap shoots
  /// with the live preview already up. From the normal ready state it shoots
  /// immediately as before.
  Future<void> _shutterTap() async {
    if (_sending) return;
    if (!cameraReadyCheck) {
      _toast(_autoClosed ? '已唤醒摄像头,再点一次拍摄' : '正在打开摄像头…');
      // revive failed → _initCamera already surfaced _cameraError
      if (!await _reviveFromAutoClose()) return;
      return; // this tap woke the camera; the next one shoots
    }
    await _shoot();
  }

  /// 启动预览 tap, including from the idle shutdown: revive the camera, then
  /// run the normal toggle (host-paused gets its usual toast; a successful
  /// start clears _userStopped).
  Future<void> _previewTap() async {
    if (!cameraReadyCheck) {
      _toast('正在打开摄像头…');
      if (!await _reviveFromAutoClose()) return;
    }
    await _toggleStream();
    _touchCamera();
  }

  /// 设为主机 tap, including from the idle shutdown.
  Future<void> _makeMainTap() async {
    if (!cameraReadyCheck) {
      _toast('正在打开摄像头…');
      if (!await _reviveFromAutoClose()) return;
    }
    await _makeMain();
  }

  Future<void> _makeMain() async {
    if (_socket == null) return;
    // claim_active is only delivered on a live socket — a dead link would
    // make the success toast below a lie
    if (_link != LensLinkState.connected) {
      _toast('未连接电脑');
      return;
    }
    _socket?.makeMain();
    // optimistic: the host will confirm by resuming us (and re-pausing if it
    // disagrees); this unblocks _startStream below
    if (mounted) setState(() => _hostPaused = false);
    if (cameraReadyCheck && !_streaming) await _startStream();
    _touchCamera(); // explicit user action on the camera — idle clock restarts
    _toast('已设为主机,电脑端预览已切换为本机');
  }

  Future<void> _toggleStream() async {
    if (_recording) return; // 录制中不切换推流
    if (_streaming) {
      _userStopped = true; // explicit user intent: preview stays OFF
      await _stopStream();
    } else {
      await _startStream(); // clears _userStopped on success
    }
  }

  Future<void> _startStream() async {
    if (_recording) return; // 录制中不允许开推流（开录会占掉 image stream surface）
    if (_server?.isRemote == true) {
      // 远程连接带宽有限：默认禁用实时预览推流（显式点击才提示，被动路径已过滤）
      _toast('远程连接不支持实时预览推流');
      return;
    }
    if (_hostPaused) {
      // another device owns the PC preview; the way out is claiming it
      _toast('其他设备正在使用电脑端预览,点「设为主机」可切回本机');
      return;
    }
    final camera = _camera;
    if (camera == null || !camera.value.isInitialized) return;
    if (_streaming) return;
    setState(() => _streaming = true);
    try {
      await camera.startImageStream(_onCameraImage).timeout(_cameraStreamRestoreTimeout);
    } catch (e) {
      debugPrint('[lens-mate] startImageStream failed: $e');
      if (mounted) setState(() => _streaming = false);
      _toast('预览启动失败,请重试');
      return;
    }
    // only a SUCCESSFUL start clears the explicit-stop intent — a failed one
    // must not re-arm passive auto-stream on the next camera open
    _userStopped = false;
    // announce the SENSOR frame shape + rotation so PC-side canvases can
    // draw it upright (rotation is a display-side concern now)
    _announceStream();
  }

  Future<void> _stopStream() async {
    final camera = _camera;
    if (camera == null || !_streaming) return;
    // flip the flag BEFORE awaiting: a second tap while stopImageStream is
    // in flight would otherwise double-stop and throw
    if (mounted) setState(() => _streaming = false);
    try {
      // Camera2's platform stop has no timeout on its own — bound it, or a
      // hung stop blocks _autoCloseCamera and every later release
      await camera.stopImageStream().timeout(_cameraStopStreamTimeout);
    } catch (e) {
      debugPrint('[lens-mate] stopImageStream failed: $e');
    }
  }

  /// Host asked this phone to pause (another device owns the preview) or resume
  /// (control switched back). Pausing keeps the connection + upload usable.
  Future<void> _onHostPreviewState(bool active) async {
    if (!active) {
      // NOTE: a host pause must NOT clear _userStopped — "user stopped, then
      // got parked, then got resumed" still ends OFF, honoring the last
      // explicit user intent. Only 启动预览/设为主机 clear the flag.
      await _stopStream();
      if (!mounted) return;
      // reconnect handshakes re-send pause — only surface it once
      if (_hostPaused) return;
      setState(() => _hostPaused = true);
      _longToast('其他设备正在使用电脑端预览;本机仍可正常上传图片');
    } else {
      if (mounted) setState(() => _hostPaused = false);
      // reconnect handshakes re-send resume — never override an explicit
      // user stop; only "设为主机" (which cleared the flag) resumes seamlessly
      if (cameraReadyCheck && !_userStopped && _server?.isRemote != true) await _startStream();
    }
  }

  /// Clockwise degrees to upright the sensor-oriented buffer (0 = landscape).
  /// Reads the live window size (not MediaQuery, which lags a frame when
  /// called from didChangeMetrics).
  int _streamRotation() {
    final sensor = _camera?.description.sensorOrientation ?? 90;
    if (_physLandscape) {
      // Landscape has TWO flavors. Measured on-device: leaning the phone
      // LEFT (top toward the left, ax > 0) is the sensor's native upright
      // side for the usual 90° sensor (rotation 0); leaning RIGHT flips the
      // buffer upside down (180). Getting this backwards makes BOTH leans
      // render upside-down on the PC.
      final base = _physLeanLeft ? sensor + 270 : sensor + 90;
      return ((base % 360) + 360) % 360;
    }
    // physical (sensor) orientation, independent of system auto-rotate
    final b = ((sensor / 90) % 4 + 4) % 4;
    return b == 3 ? 270 : 90;
  }

  void _onCameraImage(CameraImage image) {
    _camFrames++;
    if (!_streaming) return;
    final p = widget.store.previewParams;
    // Preview quality tier: "medium" (= the host-advertised baseline) leaves
    // the pushed params untouched; every other tier replaces all four values.
    // Re-read per frame, so a settings change applies to the very next frame
    // — no camera rebuild, no reconnect.
    final tier = _previewTierParams[widget.store.previewQuality];
    // a 0 fps (mis)config must not raise IntegerDivisionByZero per frame
    final fps = tier?.$4 ?? ((p['fps'] ?? 10) <= 0 ? 10 : (p['fps'] ?? 10));
    final minGap = 1000 ~/ fps;
    final now = DateTime.now();
    if (now.difference(_lastFramePushed).inMilliseconds < minGap) {
      _gapDrops++;
      return;
    }
    if (_jpegStreamMode) {
      // plugin-encoded JPEG straight off the stream: zero assembly, push it
      _lastFramePushed = now;
      _fpsWindowFrames++;
      _socket?.pushFrame(image.planes[0].bytes);
      return;
    }
    // single-flight: drop the frame while an encode is running
    if (_encoder.busy) {
      _busyDrops++;
      return;
    }
    final snap = copyYuv420(image);
    if (snap == null) {
      _snapNulls++;
      return;
    }
    _lastFramePushed = now;
    _encoder.encode(
      snap,
      tier?.$1 ?? p['maxShort'] ?? 480,
      tier?.$2 ?? p['maxLong'] ?? 854,
      tier?.$3 ?? p['quality'] ?? 70,
    );
  }

  Future<void> _shoot({String? captureId, String? note}) async {
    if (_recording) return; // 防御：录制中不拍照
    _closeToolDock(); // 按快门即收起工具条,快门动画与构图不被浮钮遮挡
    final camera = _camera;
    // NOTE: no link check here — a flaky/offline network is exactly when the
    // queue matters; the shot lands on disk and uploads when we reconnect.
    if (camera == null || !cameraReadyCheck) {
      // report so the PC-side shutter shows an error instead of silence
      if (captureId != null) _socket?.reportCapture(captureId, 'failed', 'camera unavailable');
      return;
    }
    if (_sending || DateTime.now().millisecondsSinceEpoch - _lastSendAt < 1200) {
      // throttled: tell the user (local) / the host (remote) instead of silence
      if (captureId != null) {
        _socket?.reportCapture(captureId, 'declined', 'throttled');
      } else {
        _toast('处理中,请稍候');
      }
      return;
    }
    // The _sending lock now only covers CAPTURE (takePicture → bake → crop):
    // the upload happens in the background queue, so the next shot is ready
    // as soon as this one is safely on disk.
    setState(() => _sending = true);
    _touchCamera(); // a capture — local or remote — is the idle-reset event
    try {
      // Requirement #2: a suspend arriving while takePicture is in flight must
      // not dispose the controller under it (that fails the shot) — the flag
      // makes _suspendCamera defer the release to this shoot's finally.
      _capturingPhoto = true;
      XFile file;
      try {
        file = await camera.takePicture();
      } finally {
        _capturingPhoto = false;
      }
      var bytes = await File(file.path).readAsBytes();
      // the plugin's temp copy is no longer needed once we hold the bytes
      try {
        await File(file.path).delete();
      } catch (_) {}
      // WYSIWYG: bake the photo to what the viewfinder showed at shutter
      // time. takePicture pixels are always portrait-upright (CameraX bakes
      // the display rotation and this app is portrait-locked), so the extra
      // spin vs. the preview is (streamRotation - sensorOrientation) mod 360
      // — 0 when held upright, ±90 when leaned. Without this, photos sent to
      // the PC ignore the preview orientation entirely.
      final extra = ((_streamRotation() - camera.description.sensorOrientation) % 360 + 360) % 360;
      if (extra != 0) {
        bytes = await compute(_rotateJpeg, _RotateArgs(bytes, extra));
      }
      // pre-shrink oversized captures before the crop screen (decode cost
      // there is O(pixels)); the quality preset is applied on the FINAL bytes
      final maxBytes = widget.store.maxUploadBytes;
      if (bytes.length > maxBytes) {
        bytes = await compute(_fit, _FitArgs(bytes, maxBytes, 4096));
      }
      if (_cropBeforeSend) {
        if (!mounted) return;
        final cropped = await Navigator.of(context).push<Uint8List>(
          MaterialPageRoute(
            builder: (_) => CropScreen(
              bytes: bytes,
              defaultCropRatio: widget.store.defaultCropRatio,
            ),
          ),
        );
        // cancel/back on the cropper discards the photo entirely — never send it
        if (cropped == null) {
          if (captureId != null) _socket?.reportCapture(captureId, 'declined', 'cancelled');
          _toast('已丢弃本次照片');
          return;
        }
        bytes = cropped;
      }
      // Work-chat handoff: when the work composer armed a capture, a LOCAL
      // shutter's JPEG goes to the work conversation instead of the camera
      // upload queue — the callback adds it as a draft attachment and flips
      // the user back. Remote shutters (captureId != null, model-initiated)
      // always take the normal queue path: the model asked for THAT photo.
      // Runs BEFORE the upload-quality preset: the handoff compresses with
      // its own budget (_fitWorkImage), and letting the main queue's preset
      // (e.g. ultra-low 320px) grind it first would double-compress a photo
      // meant to be readable in the chat.
      final handoff = captureId == null ? pendingWorkCapture.value : null;
      if (handoff != null) {
        pendingWorkCapture.value = null;
        _toast('已转交工作对话');
        handoff.call(bytes, _shotName());
        return;
      }
      bytes = await _applyUploadQuality(bytes);
      await UploadQueue.instance.enqueue(
        bytes: bytes,
        name: _shotName(),
        note: note,
        captureId: captureId,
      );
      // taken = shot captured and safely queued; the queue owns the rest
      if (captureId != null) _socket?.reportCapture(captureId, 'taken');
      final pending = UploadQueue.instance.pendingCount;
      _toast(pending > 1 ? '已加入上传队列,待传 $pending 张' : '已加入上传队列');
    } catch (e) {
      _toast('拍摄失败');
      if (captureId != null) _socket?.reportCapture(captureId, 'failed', e.toString());
    } finally {
      _lastSendAt = DateTime.now().millisecondsSinceEpoch;
      if (mounted) setState(() => _sending = false);
      // a camera_idle that arrived mid-shot runs now — EVERY shoot path
      // (local shutter, remote-ready, remote-revive) funnels through this
      // finally, so a parked idle can never dangle until some future
      // remote-revive happens to consume it
      if (_pendingHostIdle) {
        _pendingHostIdle = false;
        unawaited(_onHostCameraControl('camera_idle', null));
      }
      // Requirement #2: if the user left the viewfinder while this capture was
      // in flight, the suspend that was deferred in _suspendCamera acts now —
      // takePicture is done, so releasing can no longer kill the photo. A shot
      // whose camera was woken OFF-tab (remote shutter / work handoff) also
      // closes here: the camera only exists for the capture itself.
      if (!_viewfinderVisible) {
        _suspendCamera();
      } else {
        _finishDeferredRelease();
      }
    }
  }

  /// Enforce the user's upload-quality preset on the FINAL upload bytes
  /// (after rotation and cropping). Runs on the UI isolate but delegates the
  /// heavy decode/encode to worker isolates via compute.
  Future<Uint8List> _applyUploadQuality(Uint8List bytes) async {
    final maxBytes = widget.store.maxUploadBytes;
    switch (widget.store.uploadQuality) {
      case LensStore.qualityMedium:
        return compute(_normalize, _NormArgs(bytes, maxBytes, 2048, 88));
      case LensStore.qualityLow:
        return compute(_normalize, _NormArgs(bytes, maxBytes, 1280, 80));
      case LensStore.qualityVeryLow:
        return compute(_normalize, _NormArgs(bytes, maxBytes, 960, 80));
      case LensStore.qualityUltraLow:
        return compute(_normalize, _NormArgs(bytes, maxBytes, 320, 60));
      default: // high: original bytes unless they exceed the receiver's ceiling
        return bytes.length > maxBytes ? compute(_fit, _FitArgs(bytes, maxBytes, 4096)) : bytes;
    }
  }

  String _shotName() {
    final t = DateTime.now();
    String two(int n) => n.toString().padLeft(2, '0');
    return 'shot_${t.year}${two(t.month)}${two(t.day)}_${two(t.hour)}${two(t.minute)}${two(t.second)}.jpg';
  }

  // ── 视频录制（1.3.7：长按快门 1.5s 开始 / 录制中点击快门停止）──────────

  String _videoName() {
    final t = DateTime.now();
    String two(int n) => n.toString().padLeft(2, '0');
    return 'vid_${t.year}${two(t.month)}${two(t.day)}_${two(t.hour)}${two(t.minute)}${two(t.second)}.mp4';
  }

  /// 录像时长 `mm:ss`（顶栏 REC / 快门上方提示 / 入队 toast 共用）。
  String _fmtElapsed(Duration d) {
    final s = d.inSeconds < 0 ? 0 : d.inSeconds;
    final m = s ~/ 60;
    final sec = s % 60;
    return '${m.toString().padLeft(2, '0')}:${sec.toString().padLeft(2, '0')}';
  }

  /// 长按快门 1.5 秒触发：按 `LensStore.videoQuality` 对应分辨率/码率录像。
  /// 档位与当前 controller 不同则按目标 preset 重建相机；开录前必须停推流
  /// （camera_android 开录会移除 imageStream surface）；录完由
  /// [_restoreAfterRecording] 恢复默认 high 摄影档 + 录像前的推流意图。
  Future<void> _startRecording() async {
    if (_recording || _recordingBusy || _sending) return;
    _closeToolDock();
    if (!cameraReadyCheck) {
      _toast(_autoClosed ? '已唤醒摄像头,再次长按开始录像' : '正在打开摄像头…');
      if (!await _reviveFromAutoClose()) return;
      return; // 本次只唤醒相机,下一次长按才开始录像
    }
    if (!mounted) return;
    _recordingBusy = true;
    setState(() => _holdingShutter = false);
    _touchCamera();
    final quality = widget.store.videoQuality;
    final target = videoResolutionPreset(quality);
    if (target != _activePreset) {
      _cameraPresetOverride = target;
      await _initCamera();
      if (!mounted) return;
      if (!cameraReadyCheck || _activePreset != target) {
        _cameraPresetOverride = null;
        _toast('切换录像分辨率失败');
        _finishRecordingState();
        if (cameraReadyCheck) await _initCamera();
        return;
      }
    }
    if (!mounted) return;
    if (!_viewfinderVisible) {
      // 切分辨率期间离开了取景页：不开始录像，复位并释放相机
      _cameraPresetOverride = null;
      _finishRecordingState();
      _suspendCamera();
      return;
    }
    _streamBeforeRecording = _streaming && !_hostPaused && !_userStopped;
    await _stopStream();
    if (!mounted) return;
    if (!_viewfinderVisible) {
      await _restoreAfterRecording();
      _finishRecordingState();
      _suspendCamera();
      return;
    }
    final cam = _camera;
    if (cam == null || !cam.value.isInitialized) {
      await _restoreAfterRecording();
      _finishRecordingState();
      _toast('相机未就绪,无法开始录像');
      return;
    }
    try {
      await cam.startVideoRecording().timeout(const Duration(seconds: 6));
    } catch (e) {
      debugPrint('[lens-mate] startVideoRecording failed: $e');
      _toast('录像启动失败');
      await _restoreAfterRecording();
      _finishRecordingState();
      return;
    }
    if (!mounted) {
      try {
        final f = await cam.stopVideoRecording().timeout(const Duration(seconds: 3));
        try {
          await File(f.path).delete();
        } catch (_) {}
      } catch (_) {}
      return;
    }
    if (!_viewfinderVisible) {
      // 启动录像期间离开取景页：立即停录并丢弃临时文件，释放相机
      try {
        final f = await cam.stopVideoRecording().timeout(const Duration(seconds: 3));
        try {
          await File(f.path).delete();
        } catch (_) {}
      } catch (_) {}
      _cameraPresetOverride = null;
      _finishRecordingState();
      unawaited(_releaseCamera());
      return;
    }
    setState(() {
      _recording = true;
      _recordingBusy = false;
      _holdingShutter = false;
      _recordingStartedAt = DateTime.now();
      _recordingElapsed = Duration.zero;
      _recordingQuality = quality;
    });
    _recordingTicker?.cancel();
    _recordingTicker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!_recording) return;
      final started = _recordingStartedAt;
      if (started == null) return;
      final el = DateTime.now().difference(started);
      if (mounted) setState(() => _recordingElapsed = el);
      _touchCamera();
      if (el.inSeconds >= maxVideoRecordSeconds) unawaited(_stopRecording());
    });
    _toast('开始录像');
  }

  Future<void> _stopRecording() async {
    if (!_recording || _recordingBusy) return;
    _recordingBusy = true;
    if (mounted) setState(() {});
    _recordingTicker?.cancel();
    _recordingTicker = null;
    final cam = _camera;
    final started = _recordingStartedAt;
    final quality = _recordingQuality;
    final elapsed = started == null ? Duration.zero : DateTime.now().difference(started);
    XFile? file;
    try {
      if (cam != null && cam.value.isInitialized) {
        file = await cam.stopVideoRecording().timeout(const Duration(seconds: 10));
      }
    } catch (e) {
      debugPrint('[lens-mate] stopVideoRecording failed: $e');
    }
    if (mounted) {
      setState(() {
        _recording = false;
        _recordingStartedAt = null;
        _recordingElapsed = Duration.zero;
        _holdingShutter = false;
      });
    } else {
      _recording = false;
    }
    await _restoreAfterRecording();
    if (file == null) {
      _toast('录像失败');
      _finishRecordingState();
      return;
    }
    try {
      final f = File(file.path);
      final len = await f.length();
      if (elapsed.inMilliseconds < 500 || len < 4096) {
        try {
          await f.delete();
        } catch (_) {}
        _toast('录制时间太短,已丢弃');
        _finishRecordingState();
        return;
      }
      final limit = widget.store.maxVideoUploadBytes;
      if (len > limit) {
        try {
          await f.delete();
        } catch (_) {}
        _toast('录像超过电脑端大小上限(${(limit / (1024 * 1024)).round()}MB)');
        _finishRecordingState();
        return;
      }
      await UploadQueue.instance.enqueueFile(
        sourcePath: file.path,
        name: _videoName(),
        kind: 'video',
        mediaType: 'video/mp4',
        durationMs: elapsed.inMilliseconds,
        quality: quality,
      );
      _toast('已加入上传队列(录像 ${_fmtElapsed(elapsed)})');
    } catch (e) {
      debugPrint('[lens-mate] video save/enqueue failed: $e');
      _toast('录像保存失败');
      try {
        await File(file.path).delete();
      } catch (_) {}
    }
    _finishRecordingState();
  }

  /// 录像收尾时的"真正可见"判定：取景页在前台且 App 处于 resumed。
  /// 退后台（inactive/paused/hidden）时 _viewfinderVisible 仍可能为 true
  /// （tab 没切、没有盖路由），不能据此在后台重建相机或跳过释放。
  bool get _recordingVisible =>
      _viewfinderVisible &&
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;

  /// 录像结束/失败后恢复默认摄影档（high）并按录像前的推流意图恢复推流。
  Future<void> _restoreAfterRecording() async {
    final wantStream = _streamBeforeRecording;
    _streamBeforeRecording = false;
    if (_cameraPresetOverride != null) {
      _cameraPresetOverride = null;
      if (mounted && _recordingVisible) {
        await _initCamera();
      }
    }
    if (wantStream &&
        mounted &&
        _recordingVisible &&
        cameraReadyCheck &&
        !_hostPaused &&
        !_userStopped &&
        !_recording &&
        _server?.isRemote != true &&
        !_streaming) {
      await _startStream();
    }
  }

  void _finishRecordingState() {
    _recordingTicker?.cancel();
    _recordingTicker = null;
    if (mounted) {
      setState(() {
        _recordingBusy = false;
        _recording = false;
        _holdingShutter = false;
        _recordingStartedAt = null;
        _recordingElapsed = Duration.zero;
      });
    } else {
      _recordingBusy = false;
      _recording = false;
    }
    if (_releaseWhenRecordingEnds) {
      _releaseWhenRecordingEnds = false;
      _releaseFallback?.cancel();
      _releaseFallback = null;
      if (!_recordingVisible) {
        unawaited(_releaseCamera());
      }
    }
  }

  /// Pick one or more images from the gallery and queue them for upload.
  ///
  /// - Crop mode ON: a single continuous session — each image is cropped,
  ///   then queued, then the next one is loaded in-place (never bouncing
  ///   back to the viewfinder). The ✕ discards all remaining images.
  /// - Crop mode OFF: all images are queued as a batch.
  ///
  /// Queueing (not sending) keeps the UI responsive and gives every picture
  /// the queue's retry/backoff behaviour for free.
  Future<void> _pickFromGallery() async {
    if (_recording) {
      _toast('录制中请先停止录像');
      return;
    }
    // Gallery picks bypass the armed handoff — the work chat only consumes
    // the SHUTTER's JPEG. An armed callback left alive here keeps the banner
    // up ("本次拍摄将发送到工作对话") while the photos take the gallery path,
    // and silently hijacks the NEXT local shutter into a work draft. Clear it
    // up front: picking up the gallery voids the handshake (also covers the
    // user cancelling the picker).
    pendingWorkCapture.value = null;
    final files = await ImagePicker().pickMultiImage(limit: 12);
    if (files.isEmpty || !mounted) return;
    final maxBytes = widget.store.maxUploadBytes;

    if (_cropBeforeSend) {
      // Read every picked image up front so the crop session can advance
      // without touching the gallery/IO layer between crops.
      final batchBytes = <Uint8List>[];
      final batchNames = <String>[];
      for (final f in files) {
        var bytes = await readPickedBytes(f);
        if (bytes.length > maxBytes) bytes = await compute(_fit, _FitArgs(bytes, maxBytes, 4096));
        batchBytes.add(bytes);
        batchNames.add(_galleryName(f.name));
      }
      if (!mounted) return;
      await Navigator.of(context).push<int>(
        MaterialPageRoute(
          builder: (_) => CropScreen(
            bytes: batchBytes.first,
            batch: batchBytes,
            batchNames: batchNames,
            // silent: per-item toasts would fight the crop screen's overlay;
            // enqueueing is fast, so the overlay barely shows
            onBatchUpload: (b, name) async {
              final finalBytes = await _applyUploadQuality(b);
              await UploadQueue.instance.enqueue(bytes: finalBytes, name: _asJpegNameIfNeeded(name, finalBytes));
            },
            defaultCropRatio: widget.store.defaultCropRatio,
          ),
        ),
      );
      if (!mounted) return;
      final pending = UploadQueue.instance.pendingCount;
      if (pending > 0) _toast(pending > 1 ? '已加入上传队列,待传 $pending 张' : '已加入上传队列');
      return;
    }

    // Crop OFF: queue the whole batch; the worker uploads serially in order.
    for (final f in files) {
      if (!mounted) return;
      var bytes = await readPickedBytes(f);
      bytes = await _applyUploadQuality(bytes);
      await UploadQueue.instance.enqueue(bytes: bytes, name: _asJpegNameIfNeeded(_galleryName(f.name), bytes));
    }
    if (!mounted) return;
    final pending = UploadQueue.instance.pendingCount;
    _toast('已加入上传队列 $pending 张');
  }

  String _galleryName(String name) {
    final clean = name.replaceAll(RegExp(r'[^\w.\-]+'), '_');
    // strip the ORIGINAL extension before appending ours (no more
    // "IMG_001.png_12345.png"), but remember whether it was a PNG
    final isPng = clean.toLowerCase().endsWith('.png');
    var base = clean.isEmpty ? 'photo' : clean;
    base = base.replaceFirst(RegExp(r'\.[A-Za-z0-9]+$'), '');
    return '${base}_${DateTime.now().millisecondsSinceEpoch % 100000}.${isPng ? 'png' : 'jpg'}';
  }

  /// Medium/low quality re-encodes gallery PNGs into JPEG bytes, but the
  /// gallery-derived name kept ".png" — the PC then saved a JPEG under a .png
  /// filename. Fix by the FINAL bytes' magic (high quality passes originals
  /// through untouched, so a true PNG keeps its honest name).
  String _asJpegNameIfNeeded(String name, Uint8List bytes) {
    final isJpeg = bytes.length > 2 && bytes[0] == 0xFF && bytes[1] == 0xD8;
    if (!isJpeg || !name.toLowerCase().endsWith('.png')) return name;
    return name.replaceFirst(RegExp(r'\.[A-Za-z0-9]+$'), '.jpg');
  }

  void _toast(String msg) => _showToast(msg, const Duration(milliseconds: 1500));

  void _longToast(String msg) => _showToast(msg, const Duration(milliseconds: 2000));

  OverlayEntry? _toastEntry;

  void _showToast(String msg, Duration duration) {
    if (!mounted) return;
    final overlay = Overlay.of(context);
    // replace any existing toast so rapid / repeated triggers never stack or
    // leave a banner stuck on screen (the "占用预览推流" bug).
    _toastEntry?.remove();
    final entry = OverlayEntry(builder: (_) => TopToast(msg));
    _toastEntry = entry;
    overlay.insert(entry);
    Future.delayed(duration, () {
      if (mounted && _toastEntry == entry) {
        entry.remove();
        _toastEntry = null;
      }
    });
  }

  bool get cameraReadyCheck => _cameraReady && (_camera?.value.isInitialized ?? false);

  void _openUploadQueue() {
    Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => UploadQueueScreen(store: widget.store)),
    );
  }

  /// Floating badge over the viewfinder's top-right: pending upload count,
  /// red when something hard-failed, pulsing border while actively sending.
  /// Tap → queue management screen. Hidden when the queue is empty.
  /// Queued-upload badge as an absolutely-positioned overlay (offline empty
  /// state uses this form).
  Widget _queueBadge() {
    return Positioned(top: 12, right: 12, child: _queueBadgeContent());
  }

  /// Badge content without positioning — the viewfinder stacks it in the
  /// top-right column together with the flash toggle and the zoom pill.
  Widget _queueBadgeContent() {
    return ValueListenableBuilder<List<UploadItem>>(
        valueListenable: UploadQueue.instance.items,
        builder: (_, items, __) {
          if (items.isEmpty) return const SizedBox.shrink();
          final failed = items.where((i) => i.status == UploadStatus.failed).length;
          final uploading = items.any((i) => i.status == UploadStatus.uploading);
          return Material(
            color: Colors.transparent,
            child: InkWell(
              borderRadius: BorderRadius.circular(16),
              onTap: _openUploadQueue,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                decoration: BoxDecoration(
                  color: failed > 0 ? const Color(0xE6B3261E) : Colors.black54,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(
                    color: uploading ? Colors.lightBlueAccent : Colors.white24,
                    width: 1,
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (uploading)
                      const SizedBox(
                        width: 12,
                        height: 12,
                        child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2),
                      )
                    else
                      Icon(
                        failed > 0 ? Icons.error_outline : Icons.cloud_upload_outlined,
                        size: 14,
                        color: Colors.white,
                      ),
                    const SizedBox(width: 4),
                    Text(
                      '${items.length}',
                      style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.bold),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    routeObserver.unsubscribe(this);
    homeTab.removeListener(_onHomeTabChanged);
    cameraSuspendRequests.removeListener(_onCameraSuspendRequested);
    _accelSub?.cancel();
    _stateSub?.cancel();
    _cmdSub?.cancel();
    _fpsTimer?.cancel();
    _idleTimer?.cancel();
    _focusHideTimer?.cancel();
    _toolDockTimer?.cancel();
    // a toast mid-flight would otherwise linger on the next screen forever
    _toastEntry?.remove();
    _toastEntry = null;
    _socket?.close();
    _encoder.stop();
    _zoom.dispose();
    _cameraOpenRetry?.cancel();
    _releaseFallback?.cancel();
    _recordingTicker?.cancel();
    _recordingTicker = null;
    final cam = _camera;
    _camera = null;
    if (cam != null) {
      if (_recording) {
        // 录制中被销毁：先尽力停掉 MediaRecorder 并删掉临时文件，再丢弃
        // controller（避免未收尾的录制器随相机 dispose 抛异常）。
        _recording = false;
        _recordingBusy = false;
        _holdingShutter = false;
        unawaited(() async {
          try {
            final f = await cam.stopVideoRecording().timeout(const Duration(seconds: 2));
            try {
              File(f.path).deleteSync();
            } catch (_) {}
          } catch (_) {}
          _abandonController(cam);
        }());
      } else {
        _abandonController(cam);
      }
    }
    // NOTE: _api is the shared long-lived client — closing it here would
    // kill the upload queue's in-flight requests. Never dispose it.
    super.dispose();
  }

  // ── layout ─────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    // F-B1 响应式断点入口：竖屏锁定下手机窗口恒为窄屏（isWideLayout=false，
    // 各分支保持原样）；宽窗口（平板/折叠屏展开/桌面，宽>高或宽>=600）走横宽
    // 分支。窗口尺寸变化经 MediaQuery 依赖自动重建，didChangeMetrics 里的
    // setState 兜底旋转瞬间的那一帧。
    final wide = isWideLayout(
      MediaQuery.of(context).size.width,
      MediaQuery.of(context).size.height,
    );
    return Scaffold(
      backgroundColor: Colors.black,
      body: Column(
        children: [
          // thin status strip (outside the video, always readable)
          _topStrip(context),
          Expanded(
            child: Stack(
              fit: StackFit.expand,
              children: [
                _cameraError != null
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.all(24),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(_cameraError!, style: const TextStyle(color: Colors.white70), textAlign: TextAlign.center),
                              const SizedBox(height: 14),
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  TextButton.icon(
                                    icon: const Icon(Icons.refresh, size: 18),
                                    label: const Text('重试'),
                                    onPressed: _initCamera,
                                  ),
                                  TextButton.icon(
                                    icon: const Icon(Icons.settings, size: 18),
                                    label: const Text('应用设置'),
                                    onPressed: openAppSettings,
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      )
                    : _previewOrEmpty(wide),
                // idle-shutdown notice: full black veil OVER the (dead) preview
                // area, UNDER the shutter chrome so the user can revive without
                // hunting for a hidden control.
                if (_autoClosed) _autoClosedOverlay(),
                // armed work-capture handoff: make the destination VISIBLE —
                // the user landed here from the work composer and the next
                // local shutter diverts to the work chat (cancellable).
                // ALWAYS mounted: an outer `if (pendingWorkCapture.value != null)`
                // used to gate the whole subtree, so the null→armed transition
                // only showed the banner when some other rebuild happened to
                // run (e.g. _initCamera's setState) — arming from the idle
                // shutdown state never lit it. The inner VLB's
                // armed == null → shrink branch owns the visibility.
                Positioned(
                    top: 8,
                    // R2-08: 横宽窗口挖孔/cutout 常在侧边 — 用侧向 inset 锚
                    // 定，竖屏 padding.left 通常为 0，行为不变。
                    left: 8 + MediaQuery.of(context).padding.left,
                    // NOT full-width: this banner sits ABOVE the preview stack
                    // in z-order, and the preview's top-right column (flash /
                    // lens / zoom, right:12) lived under a right:8 banner —
                    // painted over, and taps near it hit the banner's 取消
                    // button instead. Shrink-wrap to the content instead,
                    // reserving the button column's corner (~48px) plus a gap.
                    child: ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: MediaQuery.of(context).size.width - 64),
                      child: ValueListenableBuilder<void Function(Uint8List bytes, String name)?>(
                        valueListenable: pendingWorkCapture,
                        builder: (context, armed, _) => armed == null
                            ? const SizedBox.shrink()
                            : Container(
                                padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
                                decoration: BoxDecoration(
                                  color: const Color(0xCC2C4A66),
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    const Icon(Icons.workspaces_outline, size: 16, color: Color(0xFFFFB74D)),
                                    const SizedBox(width: 8),
                                    const Flexible(
                                      child: Text(
                                        '本次拍摄将发送到工作对话',
                                        style: TextStyle(color: Colors.white, fontSize: 12),
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    ),
                                    TextButton(
                                      onPressed: () => pendingWorkCapture.value = null,
                                      style: TextButton.styleFrom(
                                        minimumSize: const Size(44, 30),
                                        padding: const EdgeInsets.symmetric(horizontal: 8),
                                      ),
                                      child: const Text('取消', style: TextStyle(fontSize: 12, color: Colors.white70)),
                                    ),
                                  ],
                                ),
                              ),
                      ),
                    ),
                  ),
                // chrome lives here (not inside the camera stack) so the
                // shutter stays reachable in EVERY state — including the idle
                // shutdown, where reviving the camera is the whole point.
                // R2-06: SafeArea(top:false) 让快门条避开底部手势条/圆角
                // （写法与 crop_screen 的底部条一致）。
                if (_cameraError == null)
                  Align(
                    alignment: Alignment.bottomCenter,
                    child: SafeArea(
                      top: false,
                      child: _chromeBar(wide),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// Status strip above the video: link dot, stream state, target, server name.
  Widget _topStrip(BuildContext context) {
    final linkColor = switch (_link) {
      LensLinkState.connected => Colors.green,
      LensLinkState.connecting => Colors.orange,
      LensLinkState.disconnected => Colors.red,
    };
    final s = _server;
    return SafeArea(
      bottom: false,
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.fromLTRB(12, 6, 12, 6),
        color: const Color(0xEE101418),
        child: Row(
          // R2-09: 服务器名包 Flexible 后未用满的 flex 份额若留在主轴，
          // spaceEvenly 会把它摊成间隙推开整条 Row；start 保持现状视觉
          // （Expanded 吃满时 spaceEvenly 的间隙本就恒为 0）。
          mainAxisAlignment: MainAxisAlignment.start,
          children: [
            Icon(Icons.circle, size: 9, color: linkColor),
            const SizedBox(width: 6),
            // R2-09: 超长服务器名不再撑爆状态条 — 溢出省略。
            Flexible(
              child: Text(
                s == null ? '未配对' : (s.name),
                style: const TextStyle(fontSize: 12, color: Colors.white),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            // 1.3.7: 取景页顶栏也标出连接类型（远程(虚拟网) / 远程(未加密) / 远程）
            if (s != null && s.typeLabel != null) ...[
              const SizedBox(width: 6),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: const Color(0x333B7CB5),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  s.typeLabel!,
                  style: const TextStyle(fontSize: 10, color: Color(0xFF8FC1F0)),
                ),
              ),
            ],
            if (_recording) ...[
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: const Color(0x33FF5252),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 7,
                      height: 7,
                      decoration: const BoxDecoration(
                        color: Color(0xFFFF5252),
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 4),
                    Text(
                      'REC ${_fmtElapsed(_recordingElapsed)}',
                      style: const TextStyle(
                        fontSize: 11,
                        color: Color(0xFFFF5252),
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ],
                ),
              ),
            ],
            const SizedBox(width: 10),
            // persistent push-state icon: streaming vs paused-by-host
            Icon(
              _hostPaused ? Icons.pause_circle_outline : Icons.videocam,
              size: 14,
              color: _hostPaused ? Colors.white38 : Colors.green,
            ),
            const SizedBox(width: 4),
            Text(
              _hostPaused ? '预览暂停' : (_streaming ? '预览中' : '预览关'),
              style: TextStyle(fontSize: 11, color: _hostPaused ? Colors.white54 : Colors.white70),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                _relayBlocked
                    ? '经中继转发,已按「仅 P2P 直连」断开'
                    : _hostPaused
                    ? '本设备仍可上传图片'
                    : _streaming
                        ? '预览中 ${_currentFps}fps'
                        : '预览已停止',
                style: const TextStyle(fontSize: 11, color: Colors.white70),
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Show the live camera frame only when actually linked; otherwise a
  /// friendly "not connected" empty state with the dimmed illustration.
  Widget _previewOrEmpty(bool wide) {
    if (_link != LensLinkState.connected) {
      // the badge floats over the empty state too — offline shots are exactly
      // when "what's waiting to upload" matters most
      return Stack(children: [_disconnectedEmpty(), _queueBadge()]);
    }
    if (cameraReadyCheck && _camera != null) {
      return _previewArea(_camera!, wide);
    }
    // connected but camera still initialising (open / restart / lens switch)
    return Stack(
      children: [
        const BackgroundArt(widthFactor: 0.4),
        Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const CircularProgressIndicator(color: Colors.white54),
              const SizedBox(height: 12),
              Text(
                '相机启动中…',
                style: TextStyle(fontSize: 12, color: PLColors.of(context).textTertiary),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _disconnectedEmpty() {
    final connecting = _link == LensLinkState.connecting;
    // 「仅 P2P 直连」：电脑端检测到经 EasyTier 中继转发而断开（close 4009）。
    // 不是网络故障——自动重连循环仍在跑，打洞直连一恢复就接回。
    if (_relayBlocked && !connecting) {
      return Stack(
        children: [
          const BackgroundArt(widthFactor: 0.45),
          Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.link_off, color: Colors.orangeAccent, size: 42),
                  const SizedBox(height: 12),
                  const Text('未直连：经中继已断开', style: TextStyle(color: Colors.white, fontSize: 16)),
                  const SizedBox(height: 10),
                  const Text(
                    '电脑端检测到当前连接经中继转发,已按「仅 P2P 直连」设置断开。\n等待打洞直连恢复后会自动重连;也可到 设置 → 连接与配对 关闭该限制。',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: Colors.white54, fontSize: 12, height: 1.6),
                  ),
                ],
              ),
            ),
          ),
        ],
      );
    }
    // token rejected (receiver device table reset) → the only way out is
    // re-pairing; generic network advice would send the user in circles
    if (_authFailed && !connecting) {
      return Stack(
        children: [
          const BackgroundArt(widthFactor: 0.45),
          Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.qr_code_scanner, color: Colors.white54, size: 42),
                  const SizedBox(height: 12),
                  const Text('配对已失效', style: TextStyle(color: Colors.white, fontSize: 16)),
                  const SizedBox(height: 10),
                  const Text(
                    '电脑端已不再识别本机(可能重装或重置过)。\n请重新扫码配对。',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: Colors.white54, fontSize: 12, height: 1.6),
                  ),
                  const SizedBox(height: 14),
                  FilledButton.icon(
                    icon: const Icon(Icons.qr_code_scanner, size: 18),
                    label: const Text('重新配对'),
                    onPressed: () => Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (_) => PairScreen(
                          store: widget.store,
                          // deviceId is REUSED now, so server.id stays the
                          // same and this screen does NOT rebuild on key
                          // change — rebind the socket manually with the
                          // fresh token
                          onPaired: () {
                            if (!mounted) return;
                            _socket?.close();
                            _socket = null;
                            _connectSocket();
                            setState(() {});
                          },
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      );
    }
    return Stack(
      children: [
        const BackgroundArt(widthFactor: 0.45),
        Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(connecting ? Icons.sync : Icons.link_off, color: Colors.white54, size: 42),
                const SizedBox(height: 12),
                Text(
                  connecting ? '正在连接电脑…' : '未连接电脑',
                  style: const TextStyle(color: Colors.white, fontSize: 16),
                ),
                const SizedBox(height: 10),
                const Text(
                  '请确认手机与电脑在同一局域网;\n可在 设置 → 连接与配对 中切换连接,或重启电脑端 dsh。',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: Colors.white54, fontSize: 12, height: 1.6),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  /// Size of the full-bleed gesture layer over the preview (set by its
  /// LayoutBuilder on every build) — tap-to-focus normalizes against THIS,
  /// not the whole screen (top strip + chrome bar would skew Y).
  Size _gestureLayerSize = Size.zero;

  Future<void> _onFocusTap(CameraController c, Offset local) async {
    if (!widget.store.focusEnabled) return;
    final size = _gestureLayerSize.width > 0 ? _gestureLayerSize : MediaQuery.of(context).size;
    final nx = (local.dx / size.width).clamp(0.0, 1.0);
    final ny = (local.dy / size.height).clamp(0.0, 1.0);
    try {
      if (_focusLocked) await c.setFocusMode(FocusMode.auto); // unlock before re-focus
      await c.setFocusPoint(Offset(nx, ny));
    } catch (_) {}
    if (mounted) {
      setState(() {
        _focusLocal = local;
        _focusLocked = false;
        _showFocus = true;
      });
      _scheduleFocusHide();
    }
  }

  Future<void> _onFocusLock(CameraController c) async {
    if (!widget.store.focusEnabled) return;
    try {
      await c.setFocusMode(FocusMode.locked);
    } catch (_) {}
    if (mounted) {
      setState(() {
        _focusLocked = true;
        _showFocus = true;
      });
      _scheduleFocusHide();
    }
  }

  void _scheduleFocusHide() {
    _focusHideTimer?.cancel();
    _focusHideTimer = Timer(const Duration(milliseconds: 900), () {
      if (mounted) setState(() => _showFocus = false);
    });
  }

  Widget _focusIndicator() {
    if (_focusLocal == null || !_showFocus) return const SizedBox.shrink();
    // R2-10: 贴边点击时把 44px 框整个留在层内（与 _onFocusTap 同一基准尺寸
    // — 手势层大小，LayoutBuilder 尚未首跑时退回窗口尺寸）。
    final size = _gestureLayerSize.width > 0 ? _gestureLayerSize : MediaQuery.of(context).size;
    final dx = _focusLocal!.dx.clamp(22.0, size.width - 22).toDouble();
    final dy = _focusLocal!.dy.clamp(22.0, size.height - 22).toDouble();
    return Positioned(
      left: dx - 22,
      top: dy - 22,
      child: Container(
        width: 44,
        height: 44,
        decoration: BoxDecoration(
          border: Border.all(color: _focusLocked ? Colors.amber : Colors.white, width: 2),
          borderRadius: BorderRadius.circular(8),
        ),
        child: _focusLocked ? const Icon(Icons.lock, color: Colors.amber, size: 18) : null,
      ),
    );
  }

  Widget _focusLockBanner() {
    return Positioned(
      top: 12,
      left: 12,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(color: Colors.black54, borderRadius: BorderRadius.circular(6)),
        child: const Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.lock, color: Colors.amber, size: 13),
            SizedBox(width: 4),
            Text('对焦锁定', style: TextStyle(color: Colors.white, fontSize: 11)),
          ],
        ),
      ),
    );
  }

  // ── pinch zoom + flash ─────────────────────────────────────────────────────

  /// Re-read the device zoom range after every camera open and re-apply the
  /// remembered ratio. Devices without zoom control (getMin/MaxZoomLevel
  /// throws) leave _zoomMin null → gestures and the pill stay hidden.
  Future<void> _applyZoomAfterInit(CameraController c) async {
    try {
      final min = await c.getMinZoomLevel();
      final max = await c.getMaxZoomLevel();
      if (!mounted) return;
      final z = _zoom.value.clamp(min, max);
      await c.setZoomLevel(z);
      if (!mounted) return;
      setState(() {
        _zoomMin = min;
        _zoomMax = max;
        _zoom.value = z;
      });
    } catch (_) {
      // "device has no zoom" and "controller replaced mid-read" land in the
      // same catch: only wipe the capability when THIS controller is still
      // the live one — a release/init race must not erase a good device's
      // zoom range (pinch gestures and the pill would vanish until the
      // next successful open re-reads them)
      if (mounted && identical(c, _camera)) setState(() => _zoomMin = null);
    }
  }

  /// (Re-)apply the flash mode after every camera open: torch must come back
  /// after a revive, and auto/off must track the user's pick across the
  /// release/init cycles (backgrounding, covering routes, idle shutdown).
  Future<void> _applyFlash(CameraController c) async {
    try {
      await c.setFlashMode(_flash);
    } catch (_) {}
  }

  Future<void> _cycleFlash() async {
    if (_recording) return; // 录制中不改闪光灯模式
    final next = switch (_flash) {
      FlashMode.off => FlashMode.auto,
      FlashMode.auto => FlashMode.torch,
      _ => FlashMode.off,
    };
    setState(() => _flash = next);
    _touchCamera(); // toggling the light is camera activity
    final c = _camera;
    if (c != null) await _applyFlash(c);
  }

  // ── front/back lens switch (user button + host phone_camera_lens) ─────────

  List<String> _lensNames() => _availableDirections
      .where((d) => d == CameraLensDirection.front || d == CameraLensDirection.back)
      .map((d) => d.name)
      .toList();

  /// Fill the direction cache on demand (camera never opened → cache is
  /// empty; a host query/switch should still see the real device shape).
  Future<void> _ensureDirections() async {
    if (_availableDirections.isNotEmpty) return;
    try {
      final dirs = (await _availableCamerasCached()).map((c) => c.lensDirection).toSet();
      if (mounted) setState(() => _availableDirections = dirs);
    } catch (_) {}
  }

  /// Switch the preferred lens direction. Camera closed (idle shutdown) → the
  /// preference alone flips and the next explicit open picks it up; camera
  /// open → release + re-init with the new direction (the stream survives as
  /// desired state; zoom range and flash are re-read by [_initCamera]).
  /// Returns whether the direction is now live; answers [reqId] when given.
  Future<bool> _switchLens(CameraLensDirection dir, {String? reqId}) async {
    if (_recording) {
      _toast('录制中无法切换镜头');
      _socket?.reportLens(reqId, ok: false, reason: '录制中');
      return false;
    }
    await _ensureDirections();
    if (!_availableDirections.contains(dir)) {
      final name = dir == CameraLensDirection.front ? '前置' : '后置';
      _socket?.reportLens(reqId, ok: false, reason: '设备没有$name摄像头');
      return false;
    }
    if (_lensSwitching) {
      _socket?.reportLens(reqId, ok: false, reason: '正在切换镜头,请稍候重试');
      return false;
    }
    if (dir == _lensPref) {
      // no-op switch (or a query landing here): answer with the live direction
      _socket?.reportLens(reqId, ok: true, lens: _lensPref.name, available: _lensNames());
      return true;
    }
    _lensSwitching = true;
    if (mounted) setState(() => _lensPref = dir);
    try {
      await _releaseCamera();
      // Requirement #2: a host-initiated lens switch can land while the user
      // sits on another tab. The preference is already committed above, so
      // just answer — the next explicit open (or the tab return) picks the
      // new direction up. Never reopen the camera off the viewfinder.
      if (!mounted || !_viewfinderVisible) {
        _socket?.reportLens(reqId, ok: true, lens: _lensPref.name, available: _lensNames());
        return true;
      }
      await _initCamera();
      // the init may be swallowed by the busy lock (a pending re-run picks
      // the new preference up within moments) — the direction is committed
      _socket?.reportLens(reqId, ok: true, lens: _lensPref.name, available: _lensNames());
      return true;
    } catch (_) {
      // The switch failed against the enumerated device: the inventory may be
      // stale (camera unplugged / module swap) — re-enumerate next time.
      _availableCamerasCache = null;
      _socket?.reportLens(reqId, ok: false, reason: '镜头切换失败(相机被占用或初始化出错)');
      return false;
    } finally {
      _lensSwitching = false;
      if (mounted) setState(() {}); // spinner back to the switch glyph
    }
  }

  /// Host-initiated phone_camera_lens: null lens = query of the live lens
  /// (works with the camera closed — it reads preference + cached device
  /// directions), "front"/"back" = switch.
  Future<void> _onHostLens(String? lens, String? reqId) async {
    await _ensureDirections();
    if (lens != null && lens != 'front' && lens != 'back') {
      _socket?.reportLens(reqId, ok: false, reason: '未知的镜头方向: $lens');
      return;
    }
    if (lens == null) {
      _socket?.reportLens(reqId, ok: true, lens: _lensPref.name, available: _lensNames());
      return;
    }
    await _switchLens(lens == 'front' ? CameraLensDirection.front : CameraLensDirection.back, reqId: reqId);
  }

  /// Top-right lens toggle: flips front/back. Hidden on single-camera
  /// devices; shows a spinner while the release/re-init cycle runs.
  Widget _lensButton() {
    if (_availableDirections.length < 2) return const SizedBox.shrink();
    return _cameraCircleButton(
      icon: Icons.cameraswitch_outlined,
      onTap: _lensSwitching
          ? null
          : () => _switchLens(_lensPref == CameraLensDirection.front ? CameraLensDirection.back : CameraLensDirection.front),
      child: _lensSwitching
          ? const Padding(
              padding: EdgeInsets.all(9),
              child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
            )
          : null,
    );
  }

  /// Shared 40×40 hit box + 36×36 circle used by EVERY top-right camera
  /// button — one geometry for all, so the column is pixel-aligned and the
  /// gaps stay uniform.
  Widget _cameraCircleButton({
    required IconData icon,
    VoidCallback? onTap,
    bool active = false,
    Widget? child,
  }) {
    return SizedBox(
      width: 40,
      height: 40,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(20),
          onTap: onTap,
          child: Center(
            child: Container(
              width: 36,
              height: 36,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: Colors.black54,
                border: Border.all(color: active ? Colors.amber : Colors.white24),
              ),
              child: Center(
                child: child ?? Icon(icon, size: 18, color: active ? Colors.amber : Colors.white),
              ),
            ),
          ),
        ),
      ),
    );
  }

  void _onScaleStart(ScaleStartDetails d) {
    _scaleStartZoom = _zoom.value;
  }

  void _onScaleUpdate(ScaleUpdateDetails d) {
    final min = _zoomMin;
    final max = _zoomMax;
    final start = _scaleStartZoom;
    if (min == null || max == null || start == null) return;
    // scale stays exactly 1.0 for a single-finger drag — only a real pinch
    // (two pointers) may drive the zoom
    if (d.scale == 1.0 || d.pointerCount < 2) return;
    final z = (start * d.scale).clamp(min, max);
    if ((z - _zoom.value).abs() < 0.01) return;
    _zoom.value = z; // pill listens; no whole-screen setState on every tick
    _camera?.setZoomLevel(z).catchError((_) {});
  }

  // ── 收纳工具条（拍摄设置快捷入口）──────────────────────────────────────
  // 右上角原来竖排的「闪光灯 / 前后置」与新增的「上传画质」收进一个触发
  // 钮：点一下向左水平展开一排（触发钮留在最右），再点触发钮 / 点画面 /
  // 按快门 / 离开页面 / 5 秒无操作收起。「电脑端收到图片后…」保持原样，
  // 不进收纳。

  /// 右上角按钮列（wide / 窄屏共用）：队列角标 → 收纳工具条 → 电脑端设置
  /// → 变焦条。
  Widget _topRightColumn() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.end,
      mainAxisSize: MainAxisSize.min,
      children: [
        _queueBadgeContent(),
        const SizedBox(height: 8),
        _toolDockRow(),
        const SizedBox(height: 8),
        _hostSettingsButton(),
        _zoomPill(),
      ],
    );
  }

  /// 收纳行：收起时只有触发钮；展开时向左生长 [画质][闪光灯][翻转]。
  /// AnimatedSize 负责宽度过渡（右对齐，按钮列整体贴右缘不动）。
  Widget _toolDockRow() {
    final hasLens = _availableDirections.length >= 2;
    return AnimatedSize(
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOutCubic,
      alignment: Alignment.centerRight,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_toolDockOpen) ...[
            _qualityButton(),
            const SizedBox(width: 8),
            _flashButton(),
            if (hasLens) ...[
              const SizedBox(width: 8),
              _lensButton(),
            ],
            const SizedBox(width: 8),
          ],
          _cameraCircleButton(
            icon: _toolDockOpen ? Icons.close : Icons.tune,
            active: _toolDockOpen,
            onTap: _toggleToolDock,
          ),
        ],
      ),
    );
  }

  /// 上传画质快捷钮：钮面显示当前档位单字（原/高/中/低/极）；点开底部
  /// 弹层与设置页同一份档位表，选中立即写 store——下一次快门就用新档。
  Widget _qualityButton() {
    final entry = uploadQualityEntry(widget.store.uploadQuality);
    return _cameraCircleButton(
      icon: Icons.photo_size_select_large,
      onTap: _pickUploadQualityFromDock,
      child: Text(
        entry.$2.substring(0, 1),
        style: const TextStyle(
          fontSize: 13,
          fontWeight: FontWeight.w700,
          color: Colors.white,
        ),
      ),
    );
  }

  void _toggleToolDock() {
    if (_recording) return; // 录制中不收展工具条
    _toolDockTimer?.cancel();
    final next = !_toolDockOpen;
    setState(() => _toolDockOpen = next);
    if (next) {
      _toolDockTimer = Timer(const Duration(seconds: 5), () {
        _toolDockTimer = null;
        if (mounted && _toolDockOpen) setState(() => _toolDockOpen = false);
      });
    }
  }

  void _closeToolDock() {
    _toolDockTimer?.cancel();
    _toolDockTimer = null;
    if (_toolDockOpen && mounted) setState(() => _toolDockOpen = false);
  }

  /// 取景页的「上传画质」快捷选择——与设置页同一份档位/说明（深色底适配
  /// 相机页）。选中即落盘；拍照链路每次 _shoot 都重读 store，无需重开相机。
  Future<void> _pickUploadQualityFromDock() async {
    if (_recording) return;
    _toolDockTimer?.cancel();
    _toolDockTimer = null;
    _touchCamera();
    final current = widget.store.uploadQuality;
    final c = PLColors.of(context);
    final picked = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (ctx) => SafeArea(
        top: false,
        child: Container(
          decoration: BoxDecoration(
            color: c.containerBg,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(22)),
            border: Border(top: BorderSide(color: c.divider)),
          ),
          padding: const EdgeInsets.fromLTRB(20, 10, 20, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Center(
                child: Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                    color: c.textDisabled,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              const SizedBox(height: 14),
              Text(
                '上传画质',
                style: TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w700,
                  color: c.textPrimary,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                '控制拍照上传到电脑的图片尺寸；与 设置 → 拍摄与上传 同一档位',
                style: TextStyle(fontSize: 12, color: c.textTertiary),
              ),
              const SizedBox(height: 6),
              for (final e in uploadQualityOptions)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(
                    current == e.$1
                        ? Icons.check_circle
                        : Icons.radio_button_unchecked,
                    color: current == e.$1 ? c.accent : c.textDisabled,
                  ),
                  title: Text(
                    e.$2,
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w500,
                      color: c.textPrimary,
                    ),
                  ),
                  subtitle: Text(
                    e.$3,
                    style: TextStyle(fontSize: 12, color: c.textTertiary),
                  ),
                  onTap: () => Navigator.pop(ctx, e.$1),
                ),
            ],
          ),
        ),
      ),
    );
    if (!mounted) return;
    _closeToolDock(); // 选完（或取消）回画面时工具条已收起
    if (picked == null || picked == current) return;
    await widget.store.setUploadQuality(picked);
    if (!mounted) return;
    setState(() {}); // 钮面单字立即更新
    _toast('上传画质：${uploadQualityEntry(picked).$2}');
  }

  /// Top-right flash toggle: off → auto → torch. Torch lights up amber.
  Widget _flashButton() {
    return _cameraCircleButton(
      icon: switch (_flash) { FlashMode.torch => Icons.flash_on, FlashMode.auto => Icons.flash_auto, _ => Icons.flash_off },
      active: _flash == FlashMode.torch,
      onTap: _cycleFlash,
    );
  }

  /// Top-right entry for the mirrored host settings ("电脑端收到图片后…").
  Widget _hostSettingsButton() {
    return _cameraCircleButton(
      icon: Icons.folder_outlined,
      onTap: _openHostCaptureSheet,
    );
  }

  Future<void> _openHostCaptureSheet() async {
    if (_recording) return;
    final server = _server;
    if (server == null) return;
    _touchCamera();
    var snapshot = _hostCapture;
    try {
      final fresh = await _api.appSettings(server);
      snapshot = fresh;
      if (mounted) setState(() => _hostCapture = fresh);
    } catch (_) {
      // old/offline host: open with the cached mirror; the sheet explains why
      // a tap may fail to persist.
    }
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => _HostCaptureSheet(
        api: _api,
        server: server,
        initial: snapshot,
        onChanged: (st) {
          if (mounted) setState(() => _hostCapture = st);
        },
      ),
    );
    // 强制至少投递一项:弹层关闭时若两项都未选,自动恢复「注入本对话」。
    final after = _hostCapture;
    if (after != null && !after.saveToComposer && !after.saveToFolder) {
      try {
        final fixed = await _api.updateAppSettings(
          server,
          saveToComposer: true,
          saveToFolder: false,
          saveDir: after.saveDir,
        );
        if (mounted) setState(() => _hostCapture = fixed);
      } catch (_) {
        // host 不可达时由上传路由兜底(两项都未选按注入处理)
      }
    }
  }

  /// Zoom ratio pill — hidden while at 1.0x (nothing to report), appears on
  /// the first pinch and reports the true (possibly optical) magnification.
  Widget _zoomPill() {
    return ValueListenableBuilder<double>(
      valueListenable: _zoom,
      builder: (_, z, __) {
        if (_zoomMin == null || z <= 1.01) return const SizedBox.shrink();
        return Container(
          margin: const EdgeInsets.only(top: 8),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          decoration: BoxDecoration(color: Colors.black54, borderRadius: BorderRadius.circular(12)),
          child: Text(
            '${z.toStringAsFixed(1)}x',
            style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.bold),
          ),
        );
      },
    );
  }

  Widget _previewArea(CameraController c, bool wide) {
    final ps = c.value.previewSize;
    final w = (ps?.width ?? 360).toDouble();
    final hh = (ps?.height ?? 640).toDouble();
    final shortSide = w < hh ? w : hh;
    final longSide = w < hh ? hh : w;
    final aspect = shortSide / longSide; // preview always portrait (not rotated)
    final zoomAvailable = _zoomMin != null;

    return Stack(
      fit: StackFit.expand,
      children: [
        // black letterbox bars come from the scaffold background
        Center(
          child: wide
              // R2-02: 横宽分支按传感器帧的宽高比换算 — 竖幅 texture 旋转
              // 90° 成横幅（RotatedBox 交换布局约束，比例互补故不变形），
              // 在可视区内最大化铺满，多余方向留黑边（与窄屏 letterbox 同
              // 语义）。手机竖屏恒走下方原分支，零变化。
              ? AspectRatio(
                  aspectRatio: longSide / shortSide,
                  child: RotatedBox(quarterTurns: 1, child: CameraPreview(c)),
                )
              : AspectRatio(
                  aspectRatio: aspect,
                  child: CameraPreview(c),
                ),
        ),
        // one gesture layer for tap-to-focus / long-press-lock / pinch-zoom:
        // the arena sorts them out (tap wins a still single finger, scale wins
        // a two-finger pinch, long-press wins a held finger). The LayoutBuilder
        // captures the layer's own size for focus-point normalization.
        if (widget.store.focusEnabled || zoomAvailable)
          Positioned.fill(
            child: LayoutBuilder(
              builder: (_, constraints) {
                _gestureLayerSize = constraints.biggest;
                return GestureDetector(
                  behavior: HitTestBehavior.translucent,
                  onTapUp: widget.store.focusEnabled ? (d) => _onFocusTap(c, d.localPosition) : null,
                  onLongPress: widget.store.focusEnabled ? () => _onFocusLock(c) : null,
                  onScaleStart: zoomAvailable ? _onScaleStart : null,
                  onScaleUpdate: zoomAvailable ? _onScaleUpdate : null,
                );
              },
            ),
          ),
        _focusIndicator(),
        // the lock banner is PERSISTENT while locked (user request): the 900ms
        // hide timer only owns the tap-focus indicator, not this badge — it
        // disappears when the lock is released (refocus tap clears _focusLocked)
        if (_focusLocked) _focusLockBanner(),
        // 展开工具条时，画面先有一层"点外部收起"的透明层（在按钮列下方，
        // 不挡按钮）；展开态第一下点画面是收起而非对焦，符合弹出层惯例。
        if (_toolDockOpen)
          Positioned.fill(
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onTap: _closeToolDock,
            ),
          ),
        // top-right column: queue badge → tool dock(画质/闪光灯/翻转) →
        // host settings → zoom pill, stacked in ONE Positioned so they never
        // overlap each other.
        // R2-03: 横宽分支改为右缘垂直居中（StackFit.expand 下 Align 占满全
        // 层），避免贴顶撞状态元素；窄屏保持贴顶原样。
        if (wide)
          Align(
            alignment: Alignment.centerRight,
            child: Padding(
              padding: const EdgeInsets.only(right: 12),
              child: _topRightColumn(),
            ),
          )
        else
          Positioned(
            top: 12,
            right: 12,
            child: _topRightColumn(),
          ),
      ],
    );
  }

  /// Black veil for the idle shutdown, per spec: 主屏黑屏 + 提示文字. The
  /// wording follows who parked the camera (idle timer vs host request).
  Widget _autoClosedOverlay() {
    final title = _closedByHost ? '电脑端已关闭摄像头' : '长时间无操作,已关闭摄像头';
    return Positioned.fill(
      child: ColoredBox(
        color: Colors.black,
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.videocam_off_outlined, color: Colors.white38, size: 42),
              const SizedBox(height: 12),
              Text(title, style: const TextStyle(color: Colors.white, fontSize: 16)),
              const SizedBox(height: 10),
              const Text(
                '点拍摄键或「启动预览」立即重新打开',
                textAlign: TextAlign.center,
                style: TextStyle(color: Colors.white54, fontSize: 12, height: 1.6),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Shutter bar (相册/裁剪/快门/启动预览/设为主机). Rendered OUTSIDE the camera
  /// stack, at the bottom of the viewfinder in every non-error state, so the
  /// camera can always be (re)started from where the user already is.
  Widget _chromeBar(bool wide) {
    // R2-04: compact/rotate 判定改为「屏幕方向（isWideLayout）与传感器
    // _physLandscape 结合」。_physLandscape（竖屏锁定下横持手机的有意设计，
    // 见 _initOrientation）原样保留并继续参与判定；宽窗口本身已是横屏，
    // 同样走 compact，但图标不需要转 90°（rotate 只属"窗口竖、握持横"的
    // 手机横持场景）。
    final compact = wide || _physLandscape;
    final rotate = _physLandscape && !wide;
    final shutter = compact ? 54.0 : 78.0;
    // min 模式下 spaceEvenly 没有剩余空间可分，子项原本紧贴 — 补显式间距
    // （max 模式不插入，children 与原布局逐项一致，竖屏零变化）。
    final gap = compact ? const SizedBox(width: 12) : null;
    return Container(
      padding: EdgeInsets.symmetric(
        vertical: compact ? 6 : 14,
        horizontal: compact ? 12 : 18,
      ),
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Colors.transparent, Colors.black87],
        ),
      ),
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Row(
            mainAxisSize: compact ? MainAxisSize.min : MainAxisSize.max,
            mainAxisAlignment: MainAxisAlignment.spaceEvenly,
            children: [
              _chromeButton(
                compact: compact,
                rotate: rotate,
                icon: Icons.photo_library_outlined,
                label: '相册',
                onTap: _pickFromGallery,
              ),
              if (gap != null) gap,
              _chromeButton(
                compact: compact,
                rotate: rotate,
                icon: _cropBeforeSend ? Icons.crop : Icons.crop_free,
                label: _cropBeforeSend ? '编辑开启' : '编辑关闭',
                // 开启态用相机橙提醒(与闪光灯/对焦锁同一色语),关闭态保持原样
                active: _cropBeforeSend,
                onTap: () => setState(() => _cropBeforeSend = !_cropBeforeSend),
              ),
              if (gap != null) gap,
              _ShutterButton(
                recording: _recording,
                busy: _sending || _recordingBusy,
                size: shutter,
                compact: compact,
                onTap: () {
                  if (_recording) {
                    _stopRecording();
                  } else {
                    _shutterTap();
                  }
                },
                onLongPress: _startRecording,
                onHoldStart: () {
                  if (mounted && !_holdingShutter) {
                    setState(() => _holdingShutter = true);
                  }
                },
                onHoldCancel: () {
                  if (mounted && _holdingShutter) {
                    setState(() => _holdingShutter = false);
                  }
                },
              ),
              if (gap != null) gap,
              _chromeButton(
                compact: compact,
                rotate: rotate,
                icon: _streaming ? Icons.videocam : Icons.videocam_off_outlined,
                label: _streaming ? '停止预览' : '启动预览',
                onTap: _previewTap,
              ),
              if (gap != null) gap,
              _chromeButton(
                compact: compact,
                rotate: rotate,
                icon: Icons.cast_connected,
                label: '设为主机',
                onTap: _socket != null ? _makeMainTap : null,
              ),
            ],
          ),
          // 提示 pill 叠在快门 Row 上方（clipBehavior: none，不占布局高度）：
          // 按住/录制状态切换时快门栏不上下跳动，手指下的快门圆位置稳定。
          if (_recording || _holdingShutter)
            Positioned(
              top: -36,
              left: 0,
              right: 0,
              child: Center(
                child: _recording ? _recordingPill() : _holdHintPill(),
              ),
            ),
        ],
      ),
    );
  }

  /// 按住快门中（长按进度推进期间）的提示 pill：教用户继续按满 1.5 秒。
  Widget _holdHintPill() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
      decoration: BoxDecoration(
        color: const Color(0xCC000000),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0x66FF5252)),
      ),
      child: const Text(
        '继续按住 1.5 秒开始录像…',
        style: TextStyle(fontSize: 11, color: Colors.white, fontWeight: FontWeight.w600),
      ),
    );
  }

  /// 录制中快门上方提示：红色倒计时 + 操作指引。
  Widget _recordingPill() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
      decoration: BoxDecoration(
        color: const Color(0xCC000000),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0x66FF5252)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 7,
            height: 7,
            decoration: const BoxDecoration(
              color: Color(0xFFFF5252),
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 6),
          Text(
            '正在录制 ${_fmtElapsed(_recordingElapsed)} · 点击快门停止',
            style: const TextStyle(
              fontSize: 11,
              color: Color(0xFFFF5252),
              fontWeight: FontWeight.w700,
            ),
          ),
        ],
      ),
    );
  }

  Widget _chromeButton({required IconData icon, required String label, VoidCallback? onTap, bool compact = false, bool rotate = false, bool active = false}) {
    // 相机 chrome 固定黑底,active 用与闪光灯/对焦锁一致的相机橙(0xFFFFB74D),
    // 不随浅色主题变暗;非 active 完全保持原来的白/白 70。
    const activeColor = Color(0xFFFFB74D);
    final content = Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        IconButton(
          onPressed: onTap,
          visualDensity: compact ? VisualDensity.compact : null,
          icon: Icon(icon, color: active ? activeColor : Colors.white, size: compact ? 20 : 26),
        ),
        Text(label, style: TextStyle(fontSize: compact ? 10 : 11, color: active ? activeColor : Colors.white70)),
      ],
    );
    return Opacity(
      opacity: onTap == null ? 0.45 : 1,
      child: rotate ? RotatedBox(quarterTurns: _physLeanLeft ? 1 : 3, child: content) : content,
    );
  }
}

Uint8List _fit(_FitArgs args) => fitJpegBytes(args.bytes, args.maxBytes, args.maxDim);

class _FitArgs {
  final Uint8List bytes;
  final int maxBytes;
  final int maxDim;
  _FitArgs(this.bytes, this.maxBytes, this.maxDim);
}

Uint8List _normalize(_NormArgs args) =>
    normalizeJpegBytes(args.bytes, args.maxBytes, args.maxDim, args.startQuality);

class _NormArgs {
  final Uint8List bytes;
  final int maxBytes;
  final int maxDim;
  final int startQuality;
  const _NormArgs(this.bytes, this.maxBytes, this.maxDim, this.startQuality);
}

/// Bake a photo to the orientation the viewfinder showed. [clockwise] is the
/// extra clockwise spin (see _streamRotation); 0 returns the bytes untouched
/// so the common upright case pays no re-encode.
Uint8List _rotateJpeg(_RotateArgs args) {
  final decoded = img.decodeImage(args.bytes);
  if (decoded == null) return args.bytes;
  var baked = img.bakeOrientation(decoded);
  if (args.clockwise != 0) {
    baked = img.copyRotate(baked, angle: args.clockwise);
  }
  return Uint8List.fromList(img.encodeJpg(baked, quality: 92));
}

class _RotateArgs {
  final Uint8List bytes;
  final int clockwise;
  const _RotateArgs(this.bytes, this.clockwise);
}

/// Small translucent confirmation banner at the top of the screen; auto-hides
/// after ~1.5s. Never covers the shutter chrome like a bottom SnackBar did.
class TopToast extends StatefulWidget {
  final String text;
  const TopToast(this.text, {super.key});
  @override
  State<TopToast> createState() => _TopToastState();
}

class _TopToastState extends State<TopToast> {
  double _opacity = 0;
  @override
  void initState() {
    super.initState();
    // fade in; the entry is removed by the caller after a delay
    WidgetsBinding.instance.addPostFrameCallback((_) => setState(() => _opacity = 1));
  }

  @override
  Widget build(BuildContext context) {
    // R2-07: 横宽窗口挖孔/cutout 多在侧边 — 用侧向 inset 收窄横向范围，
    // 避免与挖孔重叠；竖屏保持 0 边距原样。
    final mq = MediaQuery.of(context);
    final wide = isWideLayout(mq.size.width, mq.size.height);
    return Positioned(
      top: mq.padding.top + 12,
      left: wide ? mq.padding.left : 0,
      right: wide ? mq.padding.right : 0,
      child: IgnorePointer(
        child: Center(
          child: AnimatedOpacity(
            opacity: _opacity,
            duration: const Duration(milliseconds: 220),
            child: Material(
              color: Colors.black54,
              borderRadius: BorderRadius.circular(20),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                child: Text(
                  widget.text,
                  style: const TextStyle(color: Colors.white, fontSize: 13),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Bottom sheet mirroring the host's "电脑端收到图片后…" capture settings.
/// Two INDEPENDENT checkboxes: 注入本对话 / 存至文件夹 (both may be on or
/// off). Toggling one writes straight through to the host, which broadcasts
/// the result to every view and phone. "存至文件夹" reveals the folder row;
/// its picker browses the HOST's filesystem through GET /fs/dirs.
class _HostCaptureSheet extends StatefulWidget {
  final LensApi api;
  final PairedServer server;
  final HostCaptureSettings? initial;
  final ValueChanged<HostCaptureSettings> onChanged;
  const _HostCaptureSheet({
    required this.api,
    required this.server,
    required this.initial,
    required this.onChanged,
  });

  @override
  State<_HostCaptureSheet> createState() => _HostCaptureSheetState();
}

class _HostCaptureSheetState extends State<_HostCaptureSheet> {
  HostCaptureSettings? _st;
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _st = widget.initial;
    if (_st == null) _reload();
  }

  Future<void> _reload() async {
    try {
      final st = await widget.api.appSettings(widget.server);
      if (!mounted) return;
      setState(() => _st = st);
      widget.onChanged(st);
    } catch (_) {
      if (!mounted) return;
      setState(() => _error = '读取电脑端设置失败,请确认设备已连接');
    }
  }

  Future<void> _save(HostCaptureSettings next) async {
    if (_busy) return;
    final prev = _st;
    setState(() {
      _st = next;
      _busy = true;
      _error = null;
    });
    try {
      final saved = await widget.api.updateAppSettings(
        widget.server,
        saveToComposer: next.saveToComposer,
        saveToFolder: next.saveToFolder,
        saveDir: next.saveDir,
      );
      if (!mounted) return;
      setState(() {
        _st = saved;
        _busy = false;
      });
      widget.onChanged(saved);
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _st = prev;
        _busy = false;
        _error = '保存失败,请检查电脑端连接后重试';
      });
    }
  }

  Future<void> _pickFolder() async {
    final st = _st;
    if (st == null) return;
    final start = st.effectiveSaveDir.isNotEmpty ? st.effectiveSaveDir : st.saveDir;
    final picked = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => _HostDirPicker(
        api: widget.api,
        server: widget.server,
        initialPath: start,
      ),
    );
    if (picked != null) {
      await _save(st.copyWith(saveDir: picked, effectiveSaveDir: picked));
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = PLColors.of(context);
    final st = _st;
    final inject = st?.saveToComposer ?? false;
    final folder = st?.saveToFolder ?? false;
    final path = st == null
        ? ''
        : (st.effectiveSaveDir.isNotEmpty ? st.effectiveSaveDir : st.saveDir);
    return SafeArea(
      top: false,
      child: Container(
        decoration: BoxDecoration(
          color: c.containerBg,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(22)),
          border: Border(top: BorderSide(color: c.divider)),
        ),
        padding: const EdgeInsets.fromLTRB(20, 10, 20, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Center(
              child: Container(
                width: 40,
                height: 4,
                decoration: BoxDecoration(
                  color: c.textDisabled,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            const SizedBox(height: 16),
            Row(
              children: [
                Container(
                  width: 38,
                  height: 38,
                  decoration: BoxDecoration(
                    color: c.accent.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Icon(Icons.desktop_windows_outlined, color: c.accent, size: 20),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('电脑端收到图片后…',
                          style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700, color: c.textPrimary)),
                      const SizedBox(height: 2),
                      Text('修改会立即同步到电脑端,两项可同时勾选',
                          style: TextStyle(fontSize: 12, color: c.textTertiary)),
                    ],
                  ),
                ),
                if (_busy)
                  const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)),
              ],
            ),
            const SizedBox(height: 16),
            if (st == null)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 22),
                child: Center(
                  child: Text(
                    _error ?? '正在读取电脑端设置…',
                    style: TextStyle(
                      color: _error == null ? c.textSecondary : c.danger,
                      fontSize: 13,
                    ),
                  ),
                ),
              )
            else ...[
              _optionCard(
                icon: Icons.chat_bubble_outline,
                title: '注入本对话',
                desc: '放入电脑端输入框待发送',
                on: inject,
                color: c.accent,
                onTap: () => _save(st.copyWith(saveToComposer: !inject)),
              ),
              const SizedBox(height: 10),
              _optionCard(
                icon: Icons.folder_outlined,
                title: '存至文件夹',
                desc: '把照片保存到电脑上的指定文件夹',
                on: folder,
                color: c.warning,
                onTap: () => _save(st.copyWith(saveToFolder: !folder)),
              ),
              if (folder) ...[
                const SizedBox(height: 12),
                InkWell(
                  borderRadius: BorderRadius.circular(14),
                  onTap: _pickFolder,
                  child: Container(
                    padding: const EdgeInsets.all(13),
                    decoration: BoxDecoration(
                      color: c.scaffoldBg,
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(color: c.divider),
                    ),
                    child: Row(
                      children: [
                        Icon(Icons.folder_open, color: c.warning, size: 20),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text('保存位置', style: TextStyle(fontSize: 11, color: c.textTertiary)),
                              const SizedBox(height: 3),
                              Text(
                                path.isEmpty ? '默认目录(工作目录)' : path,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: 12.5, color: c.textPrimary, height: 1.35),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        Icon(Icons.chevron_right, color: c.textTertiary, size: 20),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                Text('首次打开选择器时从电脑端的工作目录开始',
                    style: TextStyle(fontSize: 11, color: c.textTertiary, height: 1.5)),
              ],
              if (_error != null) ...[
                const SizedBox(height: 10),
                Text(_error!, style: TextStyle(fontSize: 11.5, color: c.danger)),
              ],
            ],
          ],
        ),
      ),
    );
  }

  Widget _optionCard({
    required IconData icon,
    required String title,
    required String desc,
    required bool on,
    required Color color,
    required VoidCallback onTap,
  }) {
    final c = PLColors.of(context);
    return InkWell(
      borderRadius: BorderRadius.circular(14),
      onTap: _busy ? null : onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        padding: const EdgeInsets.all(13),
        decoration: BoxDecoration(
          color: on ? color.withValues(alpha: 0.10) : c.scaffoldBg,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: on ? color : c.divider, width: on ? 1.4 : 1),
        ),
        child: Row(
          children: [
            Container(
              width: 38,
              height: 38,
              decoration: BoxDecoration(
                color: on ? color.withValues(alpha: 0.16) : c.containerBg,
                borderRadius: BorderRadius.circular(11),
              ),
              child: Icon(icon, size: 19, color: on ? color : c.textSecondary),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title,
                      style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600, color: c.textPrimary)),
                  const SizedBox(height: 3),
                  Text(desc, style: TextStyle(fontSize: 11.5, color: c.textSecondary, height: 1.35)),
                ],
              ),
            ),
            const SizedBox(width: 10),
            AnimatedContainer(
              duration: const Duration(milliseconds: 160),
              width: 23,
              height: 23,
              decoration: BoxDecoration(
                color: on ? color : Colors.transparent,
                borderRadius: BorderRadius.circular(7),
                border: Border.all(color: on ? color : c.textTertiary, width: 1.5),
              ),
              child: on ? const Icon(Icons.check, size: 16, color: Colors.white) : null,
            ),
          ],
        ),
      ),
    );
  }
}

/// Host-filesystem folder browser (GET /fs/dirs): drive roots, "home", drill
/// down into sub-directories, go up one level, then confirm the current dir.
class _HostDirPicker extends StatefulWidget {
  final LensApi api;
  final PairedServer server;
  final String initialPath;
  const _HostDirPicker({
    required this.api,
    required this.server,
    required this.initialPath,
  });

  @override
  State<_HostDirPicker> createState() => _HostDirPickerState();
}

class _HostDirPickerState extends State<_HostDirPicker> {
  HostDirListing? _listing;
  bool _loading = true;
  String? _error;
  String _path = '';

  @override
  void initState() {
    super.initState();
    _path = widget.initialPath.trim();
    _load(_path);
  }

  Future<void> _load(String path) async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final l = await widget.api.listDirs(widget.server, path);
      if (!mounted) return;
      setState(() {
        _listing = l;
        _path = l.path;
        _loading = false;
        _error = l.error;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '无法读取电脑目录,请确认设备已连接';
      });
    }
  }

  static String _join(String base, String name) {
    if (base.isEmpty) return name;
    final sep = base.contains('\\') ? '\\' : '/';
    return base.endsWith('\\') || base.endsWith('/') ? '$base$name' : '$base$sep$name';
  }

  @override
  Widget build(BuildContext context) {
    final c = PLColors.of(context);
    final l = _listing;
    return SafeArea(
      top: false,
      child: Container(
        height: MediaQuery.sizeOf(context).height * 0.72,
        decoration: BoxDecoration(
          color: c.containerBg,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(22)),
          border: Border(top: BorderSide(color: c.divider)),
        ),
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Center(
              child: Container(
                width: 40,
                height: 4,
                decoration: BoxDecoration(
                  color: c.textDisabled,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            const SizedBox(height: 14),
            Row(
              children: [
                Icon(Icons.folder_open, color: c.warning, size: 21),
                const SizedBox(width: 9),
                Expanded(
                  child: Text('选择保存文件夹',
                      style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: c.textPrimary)),
                ),
                if (l != null && l.parent != null)
                  IconButton(
                    tooltip: '上一级',
                    icon: Icon(Icons.arrow_upward, size: 19, color: c.textSecondary),
                    onPressed: () => _load(l.parent!),
                  ),
                IconButton(
                  tooltip: '关闭',
                  icon: Icon(Icons.close, size: 19, color: c.textSecondary),
                  onPressed: () => Navigator.pop(context),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              _path.isEmpty ? '主目录' : _path,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11.5, color: c.textTertiary, height: 1.4),
            ),
            const SizedBox(height: 10),
            if (l != null && (l.roots.isNotEmpty || l.home.isNotEmpty))
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final r in l.roots)
                    ActionChip(
                      label: Text(r, style: TextStyle(fontSize: 11, color: c.textSecondary)),
                      onPressed: () => _load(r),
                      backgroundColor: c.scaffoldBg,
                      side: BorderSide(color: c.divider),
                      visualDensity: VisualDensity.compact,
                    ),
                  if (l.home.isNotEmpty)
                    ActionChip(
                      avatar: Icon(Icons.home_outlined, size: 14, color: c.textSecondary),
                      label: Text('主目录', style: TextStyle(fontSize: 11, color: c.textSecondary)),
                      onPressed: () => _load(l.home),
                      backgroundColor: c.scaffoldBg,
                      side: BorderSide(color: c.divider),
                      visualDensity: VisualDensity.compact,
                    ),
                ],
              ),
            const SizedBox(height: 8),
            Expanded(
              child: Container(
                decoration: BoxDecoration(
                  color: c.scaffoldBg,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: c.divider),
                ),
                child: _loading
                    ? const Center(child: CircularProgressIndicator(strokeWidth: 2))
                    : _error != null
                        ? Center(
                            child: Padding(
                              padding: const EdgeInsets.all(16),
                              child: Text(
                                _error!,
                                textAlign: TextAlign.center,
                                style: TextStyle(fontSize: 12, color: c.danger, height: 1.5),
                              ),
                            ),
                          )
                        : l == null || l.dirs.isEmpty
                            ? Center(
                                child: Text('此文件夹下没有子文件夹',
                                    style: TextStyle(fontSize: 12, color: c.textTertiary)),
                              )
                            : ListView.separated(
                                padding: const EdgeInsets.symmetric(vertical: 4),
                                itemCount: l.dirs.length,
                                separatorBuilder: (_, __) => Divider(height: 1, color: c.divider),
                                itemBuilder: (_, i) {
                                  final name = l.dirs[i];
                                  return ListTile(
                                    dense: true,
                                    leading: Icon(Icons.folder_outlined, size: 19, color: c.warning),
                                    title: Text(name,
                                        style: TextStyle(fontSize: 13, color: c.textPrimary)),
                                    trailing:
                                        Icon(Icons.chevron_right, size: 18, color: c.textTertiary),
                                    onTap: () => _load(_join(l.path, name)),
                                  );
                                },
                              ),
              ),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: () => Navigator.pop(context),
                    child: const Text('取消'),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: FilledButton(
                    onPressed: _loading || _error != null ? null : () => Navigator.pop(context, _path),
                    child: const Text('选择此文件夹'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// 快门按钮（1.3.7 录像）：轻点拍照，按住 ≥1.5 秒开始录像，录制中轻点停止。
///
/// 用 Listener 自管指针状态，不走手势竞技场——LongPressGestureRecognizer
/// 的 500ms 长按阈值与 tap 竞争会把 <1.5s 的按压误判成拍照，无法表达
/// 「按满 1.5 秒才开录；<1.5s 松手：<400ms 视为轻点拍照、400ms~1.5s 不触发」。
/// 按住进度（_hold 0→1，1.5s）画在外圈上；onHoldStart/onHoldCancel 联动
/// chromeBar 顶部的「继续按住」提示 pill。
class _ShutterButton extends StatefulWidget {
  final bool recording;
  final bool busy;
  final double size;
  final bool compact;
  final VoidCallback onTap;
  final VoidCallback onLongPress;
  final VoidCallback? onHoldStart;
  final VoidCallback? onHoldCancel;

  const _ShutterButton({
    required this.recording,
    required this.busy,
    required this.size,
    required this.compact,
    required this.onTap,
    required this.onLongPress,
    this.onHoldStart,
    this.onHoldCancel,
  });

  @override
  State<_ShutterButton> createState() => _ShutterButtonState();
}

class _ShutterButtonState extends State<_ShutterButton> with SingleTickerProviderStateMixin {
  static const int _holdMs = 1500;
  static const int _tapMaxMs = 400;
  static const Color _recordColor = Color(0xFFFF5252);

  late final AnimationController _hold = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: _holdMs),
  );

  Timer? _timer;
  bool _fired = false; // 本次按压已触发长按（开始录像）
  bool _downRecording = false; // 按下时处于录制态 → 抬起即停止录像
  bool _holdNotified = false; // 已通知父级 onHoldStart（需配对 onHoldCancel）
  int? _pointer;
  DateTime? _downAt;

  @override
  void dispose() {
    _timer?.cancel();
    _hold.dispose();
    super.dispose();
  }

  void _notifyHoldCancel() {
    if (!_holdNotified) return;
    _holdNotified = false;
    widget.onHoldCancel?.call();
  }

  void _resetHold() {
    _timer?.cancel();
    _timer = null;
    _fired = false;
    _hold.stop();
    _hold.value = 0;
  }

  void _onPointerDown(PointerDownEvent e) {
    if (widget.busy) return; // busy：全部忽略
    if (_pointer != null) return; // 已跟踪一根手指
    _pointer = e.pointer;
    _downAt = DateTime.now();
    _fired = false;
    if (widget.recording) {
      // 录制态：按下什么也不做，抬起触发 onTap（停止录像）
      _downRecording = true;
      _hold.stop();
      _hold.value = 0;
      return;
    }
    _downRecording = false;
    _hold.forward(from: 0);
    _timer?.cancel();
    _timer = Timer(const Duration(milliseconds: _holdMs), _onHoldFired);
    _holdNotified = true;
    widget.onHoldStart?.call();
  }

  void _onHoldFired() {
    if (!mounted || _fired) return;
    _fired = true;
    _timer = null;
    HapticFeedback.mediumImpact();
    widget.onLongPress();
  }

  void _onPointerUp(PointerUpEvent e) {
    if (_pointer != e.pointer) return;
    final wasFired = _fired;
    final downRecording = _downRecording;
    final downAt = _downAt;
    final busy = widget.busy;
    _pointer = null;
    _downRecording = false;
    _downAt = null;
    _resetHold();
    _notifyHoldCancel();
    if (busy) return; // 启停录制进行中：忽略抬起（启动录像的那根手指不得立刻停录）
    if (downRecording) {
      if (!wasFired && widget.recording) widget.onTap();
      return;
    }
    if (wasFired) return; // 长按已触发录像：只复位，不再当作拍照
    final heldMs = downAt == null ? 0 : DateTime.now().difference(downAt).inMilliseconds;
    if (heldMs < _tapMaxMs) widget.onTap();
  }

  void _onPointerCancel(PointerCancelEvent e) {
    if (_pointer != e.pointer) return;
    _pointer = null;
    _downRecording = false;
    _downAt = null;
    _resetHold();
    _notifyHoldCancel();
  }

  @override
  Widget build(BuildContext context) {
    final recording = widget.recording;
    final busy = widget.busy;
    final size = widget.size;
    final ringColor = recording && !busy ? _recordColor : Colors.white;
    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: _onPointerDown,
      onPointerUp: _onPointerUp,
      onPointerCancel: _onPointerCancel,
      child: Semantics(
        button: true,
        label: recording ? '停止录像' : '拍照,长按录像',
        child: SizedBox(
          width: size,
          height: size,
          child: Stack(
            alignment: Alignment.center,
            children: [
              Container(
                width: size,
                height: size,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(color: ringColor, width: widget.compact ? 3 : 4),
                ),
                child: Padding(
                  padding: EdgeInsets.all(widget.compact ? 4 : 6),
                  child: busy
                      ? const CircularProgressIndicator(color: Colors.white)
                      : recording
                          ? Center(
                              child: Container(
                                width: 26,
                                height: 26,
                                decoration: BoxDecoration(
                                  color: _recordColor,
                                  borderRadius: BorderRadius.circular(6),
                                ),
                              ),
                            )
                          : Container(
                              decoration: const BoxDecoration(
                                shape: BoxShape.circle,
                                color: Colors.white,
                              ),
                            ),
                ),
              ),
              AnimatedBuilder(
                animation: _hold,
                builder: (_, __) {
                  final v = _hold.value;
                  if (v <= 0 || v >= 1 || recording || busy) return const SizedBox.shrink();
                  return SizedBox(
                    width: size,
                    height: size,
                    child: CircularProgressIndicator(
                      value: v,
                      strokeWidth: 3,
                      color: _recordColor,
                      backgroundColor: const Color(0x33FF5252),
                    ),
                  );
                },
              ),
            ],
          ),
        ),
      ),
    );
  }
}
