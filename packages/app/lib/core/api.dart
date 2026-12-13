import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

/// One paired receiver (one PC). Each record carries its own device identity
/// + token issued by that receiver; exactly one record is active at a time.
class PairedServer {
  /// Unique record id (the deviceId issued at pairing time).
  final String id;

  /// User-editable display name (defaults to "host:port").
  String name;
  String host;
  int port;
  String deviceId;
  String deviceName;
  String deviceModel;
  String token;
  String get baseUrl => 'http://$host:$port';

  PairedServer({
    required this.id,
    required this.name,
    required this.host,
    required this.port,
    required this.deviceId,
    required this.deviceName,
    required this.deviceModel,
    required this.token,
  });

  Map<String, String> get authHeaders => {
    'X-LM-Device': deviceId,
    'X-LM-Token': token,
  };

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'host': host,
    'port': port,
    'deviceId': deviceId,
    'deviceName': deviceName,
    'deviceModel': deviceModel,
    'token': token,
  };

  static PairedServer? fromJson(Map<String, dynamic>? json) {
    if (json == null) return null;
    final host = json['host'];
    final token = json['token'];
    if (host is! String || token is! String) return null;
    final port = (json['port'] as num?)?.toInt() ?? 8791;
    final deviceId = json['deviceId'] as String? ?? '';
    return PairedServer(
      id: json['id'] as String? ?? deviceId,
      name: json['name'] as String? ?? '$host:$port',
      host: host,
      port: port,
      deviceId: deviceId,
      deviceName: json['deviceName'] as String? ?? 'phone',
      deviceModel: json['deviceModel'] as String? ?? '',
      token: token,
    );
  }
}

class PairResult {
  final PairedServer server;
  final PreviewParams preview;
  final int maxUploadBytes;
  PairResult(this.server, this.preview, this.maxUploadBytes);
}

class PreviewParams {
  final int maxWidth;
  final int maxHeight;
  final int fps;
  final int jpegQuality;
  PreviewParams(this.maxWidth, this.maxHeight, this.fps, this.jpegQuality);
}

class UploadReceipt {
  final bool ok;
  final String? attachmentId;
  final String? reason;
  final String errorCode;
  UploadReceipt({
    required this.ok,
    this.attachmentId,
    this.reason,
    this.errorCode = '',
  });
}

class LensApi {
  final http.Client _http = http.Client();

  /// Pair with a receiver using the one-shot code from the QR payload.
  Future<PairResult> pair({
    required String host,
    required int port,
    required String code,
    required String deviceId,
    required String deviceName,
    required String deviceModel,
  }) async {
    final resp = await _http
        .post(
          Uri.parse('http://$host:$port/pair'),
          headers: {'content-type': 'application/json'},
          body: jsonEncode({
            'code': code,
            'device': {
              'id': deviceId,
              'name': deviceName,
              'model': deviceModel,
            },
          }),
        )
        .timeout(const Duration(seconds: 8));
    // Decode AFTER the status check — wrong-port services answer with HTML
    // error pages, and a raw FormatException must not leak to the UI.
    Map<String, dynamic> body;
    try {
      body = jsonDecode(resp.body) as Map<String, dynamic>;
    } catch (_) {
      throw LensApiError(
        'PAIR_FAILED',
        'HTTP ${resp.statusCode}: 该地址不是有效的配对服务',
      );
    }
    if (resp.statusCode != 200) {
      final err = body['error'] as Map<String, dynamic>?;
      throw LensApiError(
        err?['code'] as String? ?? 'PAIR_FAILED',
        err?['message'] as String? ?? 'pairing failed',
      );
    }
    final info = (body['serverInfo'] as Map<String, dynamic>?) ?? const {};
    final preview = (info['preview'] as Map<String, dynamic>?) ?? const {};
    final limits = (info['limits'] as Map<String, dynamic>?) ?? const {};
    final token = body['token'] as String?;
    if (token == null) {
      throw LensApiError('PAIR_FAILED', '配对响应缺少 token,请重试或刷新配对码');
    }
    return PairResult(
      PairedServer(
        id: deviceId,
        name: '$host:$port',
        host: host,
        port: port,
        deviceId: deviceId,
        deviceName: deviceName,
        deviceModel: deviceModel,
        token: token,
      ),
      PreviewParams(
        (preview['maxWidth'] as num?)?.toInt() ?? 854,
        (preview['maxHeight'] as num?)?.toInt() ?? 480,
        (preview['fps'] as num?)?.toInt() ?? 10,
        (preview['jpegQuality'] as num?)?.toInt() ?? 70,
      ),
      (limits['maxUploadBytes'] as num?)?.toInt() ?? 10 * 1024 * 1024,
    );
  }

  /// Upload one image; returns the receiver's receipt.
  Future<UploadReceipt> upload(
    PairedServer server, {
    required Uint8List bytes,
    required String mediaType,
    required String name,
    String? note,
    String? captureId,

    /// Idempotency key: the receiver replays the original receipt for a
    /// repeated [uploadId], so queue retries never double-store.
    String? uploadId,
    http.Client? client,
  }) async {
    final uri = Uri.parse('${server.baseUrl}/upload').replace(
      queryParameters: {
        'name': name,
        if (note?.isNotEmpty == true) 'note': note!,
        if (captureId != null) 'captureId': captureId,
        if (uploadId != null) 'uploadId': uploadId,
      },
    );
    final resp = await (client ?? _http)
        .post(
          uri,
          headers: {'content-type': mediaType, ...server.authHeaders},
          body: bytes,
        )
        .timeout(const Duration(seconds: 30));
    Map<String, dynamic> body;
    try {
      body = jsonDecode(resp.body) as Map<String, dynamic>;
    } catch (_) {
      // non-JSON error page (reverse proxy 502 HTML, …) — surface the status
      return UploadReceipt(ok: false, errorCode: 'HTTP_${resp.statusCode}');
    }
    if (resp.statusCode != 200) {
      final err = body['error'] as Map<String, dynamic>?;
      return UploadReceipt(
        ok: false,
        reason: err?['message'] as String?,
        errorCode: err?['code'] as String? ?? 'UPLOAD_FAILED',
      );
    }
    return UploadReceipt(
      ok: true,
      attachmentId: body['attachmentId'] as String?,
      // disposition label the history screen renders (saved-to-folder /
      // staged-in-composer / …) — legacy name kept for wire compatibility
      reason: body['deliverReason'] as String?,
      errorCode: '',
    );
  }

  Future<Map<String, dynamic>> status(PairedServer server) async {
    final resp = await _http
        .get(Uri.parse('${server.baseUrl}/status'), headers: server.authHeaders)
        .timeout(const Duration(seconds: 5));
    if (resp.statusCode != 200) {
      // non-JSON error page (reverse proxy 502 HTML, …) must not leak a raw
      // FormatException — surface a typed STATUS_FAILED like upload() does
      Map<String, dynamic> body;
      try {
        body = jsonDecode(utf8.decode(resp.bodyBytes)) as Map<String, dynamic>;
      } catch (_) {
        throw LensApiError('STATUS_FAILED', 'HTTP ${resp.statusCode}');
      }
      final err = body['error'] as Map<String, dynamic>?;
      throw LensApiError(
        err?['code'] as String? ?? 'STATUS_FAILED',
        err?['message'] as String? ?? 'status failed',
      );
    }
    return jsonDecode(utf8.decode(resp.bodyBytes)) as Map<String, dynamic>;
  }

  /// Host-side capture delivery settings — the PC panel's "电脑端收到图片后…".
  /// Two independent checkboxes plus the folder target.
  Future<HostCaptureSettings> appSettings(PairedServer server) async {
    final resp = await _http
        .get(
          Uri.parse('${server.baseUrl}/app-settings'),
          headers: server.authHeaders,
        )
        .timeout(const Duration(seconds: 5));
    if (resp.statusCode != 200) {
      throw LensApiError('SETTINGS_FAILED', 'HTTP ${resp.statusCode}');
    }
    return HostCaptureSettings.fromJson(
      jsonDecode(utf8.decode(resp.bodyBytes)) as Map<String, dynamic>,
    );
  }

  /// Write one or both checkboxes (and/or the folder) on the host.
  Future<HostCaptureSettings> updateAppSettings(
    PairedServer server, {
    bool? saveToComposer,
    bool? saveToFolder,
    String? saveDir,
  }) async {
    final resp = await _http
        .post(
          Uri.parse('${server.baseUrl}/app-settings'),
          headers: {'content-type': 'application/json', ...server.authHeaders},
          body: jsonEncode({
            if (saveToComposer != null) 'saveToComposer': saveToComposer,
            if (saveToFolder != null) 'saveToFolder': saveToFolder,
            // Legacy wire field: an older host (pre-双勾选) ignores the two
            // booleans but still applies this derived tri-state.
            if (saveToComposer != null && saveToFolder != null)
              'saveMode': saveToComposer && saveToFolder
                  ? 'both'
                  : saveToFolder
                  ? 'folder'
                  : 'composer',
            if (saveDir != null) 'saveDir': saveDir,
          }),
        )
        .timeout(const Duration(seconds: 5));
    if (resp.statusCode != 200) {
      throw LensApiError('SETTINGS_FAILED', 'HTTP ${resp.statusCode}');
    }
    return HostCaptureSettings.fromJson(
      jsonDecode(utf8.decode(resp.bodyBytes)) as Map<String, dynamic>,
    );
  }

  /// Browse host directories (/fs/dirs) for the mirrored folder picker.
  Future<HostDirListing> listDirs(PairedServer server, String path) async {
    final uri = Uri.parse('${server.baseUrl}/fs/dirs')
        .replace(queryParameters: {'path': path});
    final resp = await _http
        .get(uri, headers: server.authHeaders)
        .timeout(const Duration(seconds: 6));
    if (resp.statusCode != 200) {
      throw LensApiError('DIRS_FAILED', 'HTTP ${resp.statusCode}');
    }
    return HostDirListing.fromJson(
      jsonDecode(utf8.decode(resp.bodyBytes)) as Map<String, dynamic>,
    );
  }

  /// Reachability probe: true only when the receiver answers an AUTHED
  /// request — a stored token that the receiver no longer recognizes
  /// (devices.json reset) must not read as "available" for auto-switch.
  Future<bool> reachable(PairedServer server) async {
    try {
      final resp = await _http
          .get(
            Uri.parse('${server.baseUrl}/status'),
            headers: server.authHeaders,
          )
          .timeout(const Duration(seconds: 3));
      return resp.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  /// Ports the receiver's host may have fallen back to (EADDRINUSE on 8791).
  static const fallbackPorts = [
    8791,
    8792,
    8793,
    8794,
    8795,
    8796,
    8797,
    8798,
    8799,
    8800,
  ];

  /// Port-fallback rescan: probe candidate ports on [s.host] with AUTHED
  /// /status calls — a bare /info cannot distinguish OUR receiver from
  /// another phone-lens instance that happens to own the port; only "does
  /// this instance accept our token" can. Returns a copy of [s] bound to
  /// the answering port, or null when none did. The stored port is skipped:
  /// it is already known unreachable (that is what triggered the scan).
  Future<PairedServer?> rescanPort(PairedServer s) async {
    for (final p in fallbackPorts) {
      if (p == s.port) continue;
      final probe = PairedServer(
        id: s.id,
        name: s.name,
        host: s.host,
        port: p,
        deviceId: s.deviceId,
        deviceName: s.deviceName,
        deviceModel: s.deviceModel,
        token: s.token,
      );
      if (await reachable(probe)) return probe;
    }
    return null;
  }

  void dispose() => _http.close();
}

class LensApiError implements Exception {
  final String code;
  final String message;
  LensApiError(this.code, this.message);
  @override
  String toString() => '[$code] $message';
}

/// Host-side "电脑端收到图片后…" settings, mirrored into the phone sheet.
class HostCaptureSettings {
  final bool saveToComposer;
  final bool saveToFolder;
  final String saveDir;
  final String effectiveSaveDir;
  const HostCaptureSettings({
    required this.saveToComposer,
    required this.saveToFolder,
    required this.saveDir,
    required this.effectiveSaveDir,
  });

  factory HostCaptureSettings.fromJson(Map<String, dynamic> j) {
    // Older hosts only send the legacy tri-state; derive the two flags.
    final mode = j['saveMode'] as String?;
    return HostCaptureSettings(
      saveToComposer: j['saveToComposer'] is bool
          ? j['saveToComposer'] as bool
          : mode != 'folder',
      saveToFolder: j['saveToFolder'] is bool
          ? j['saveToFolder'] as bool
          : mode != 'composer',
      saveDir: (j['saveDir'] as String?) ?? '',
      effectiveSaveDir: (j['effectiveSaveDir'] as String?) ?? '',
    );
  }

  HostCaptureSettings copyWith({
    bool? saveToComposer,
    bool? saveToFolder,
    String? saveDir,
    String? effectiveSaveDir,
  }) => HostCaptureSettings(
    saveToComposer: saveToComposer ?? this.saveToComposer,
    saveToFolder: saveToFolder ?? this.saveToFolder,
    saveDir: saveDir ?? this.saveDir,
    effectiveSaveDir: effectiveSaveDir ?? this.effectiveSaveDir,
  );
}

/// One GET /fs/dirs listing: the current dir, its parent, drive roots and the
/// sub-directory names inside it.
class HostDirListing {
  final String path;
  final String? parent;
  final String home;
  final List<String> roots;
  final List<String> dirs;
  final String? error;
  const HostDirListing({
    required this.path,
    required this.parent,
    required this.home,
    required this.roots,
    required this.dirs,
    this.error,
  });

  factory HostDirListing.fromJson(Map<String, dynamic> j) => HostDirListing(
    path: (j['path'] as String?) ?? '',
    parent: j['parent'] as String?,
    home: (j['home'] as String?) ?? '',
    roots: (j['roots'] as List?)?.whereType<String>().toList() ?? const [],
    dirs: (j['dirs'] as List?)?.whereType<String>().toList() ?? const [],
    error: j['error'] as String?,
  );
}

/// Shared long-lived API client for the app's permanent consumers
/// (viewfinder + upload queue), which used to each hold a private
/// http.Client that was never disposed. Short-lived screens (pair, settings
/// subpages) still build their own. NEVER dispose this instance.
final LensApi sharedLensApi = LensApi();

/// Device-local persistence: multiple paired receivers (one active),
/// chosen target session, send history.
class LensStore {
  static const _kServers = 'lens.servers';
  static const _kActive = 'lens.activeServer';
  static const _kLegacyServer = 'lens.server';
  static const _kHistory = 'lens.history';
  static const _kPreviewParams = 'lens.previewParams';
  static const _kHistoryMode = 'lens.historyMode';
  static const _kCropRatio = 'lens.cropRatio';

  /// 1.2.3: 旧版裁剪上限被卡在 90%（手柄贴边拖不动的妥协值）。
  /// 旧值 ≤90% 且未迁移过的一律按 100% 展示；用户在新版拖动滑块后
  /// （setDefaultCropRatio）打上标记，此后完全尊重用户选择。
  static const _kCropRatioMigrated = 'lens.cropRatioMigrated100';
  static const _kFocusEnabled = 'lens.focusEnabled';
  static const _kRemoteCaptureAlert = 'lens.remoteCaptureAlert';
  static const _kWakeFocusDelayMs = 'lens.wakeFocusDelayMs';
  static const _kAutoSelect = 'lens.autoSelect';
  static const _kDeviceId = 'lens.deviceId';
  static const _kDeviceName = 'lens.deviceName';
  static const _kLimits = 'lens.limits';
  static const _kUploadQuality = 'lens.uploadQuality';
  // 「工作(Beta)」master switch: the whole work tab (session mirror + remote
  // control) stays OUT of the app (no tab, no socket, nothing) until the user
  // opts in here. Default off — beta code must never lean on main features.
  static const _kWorkBeta = 'lens.workBeta';

  // Upload quality presets (Settings → 拍摄与上传 → 上传画质), best→worst:
  // high = original camera bytes; the rest re-encode to a bounded width.
  // medium is the default (3rd of the five tiers).
  static const qualityHigh = 'high';
  static const qualityMedium = 'medium';
  static const qualityLow = 'low';
  static const qualityVeryLow = 'veryLow';
  static const qualityUltraLow = 'ultraLow';

  /// Fresh installs default to medium (volume ≈ 1/3 of the original at
  /// near-lossless quality). An EXPLICIT choice — including high — is
  /// honoured forever once written to prefs. Unknown stored values degrade
  /// to medium.
  String get uploadQuality {
    final v = _prefs.getString(_kUploadQuality);
    if (v != null &&
        (v == qualityHigh ||
            v == qualityMedium ||
            v == qualityLow ||
            v == qualityVeryLow ||
            v == qualityUltraLow)) {
      return v;
    }
    return qualityMedium;
  }

  Future<void> setUploadQuality(String v) =>
      _prefs.setString(_kUploadQuality, v);

  static const _kPreviewQuality = 'lens.previewQuality';

  // Preview-stream quality tiers (Settings → 拍摄与上传 → 推流画质). These
  // govern ONLY the live framing stream to the PC — captured photos follow
  // uploadQuality above. "medium" keeps whatever the host advertises via
  // /status preview params (the historical behaviour); the other tiers
  // override all four per-frame params locally (see _previewTierParams).
  static const previewQualityUltraLow = 'ultraLow';
  static const previewQualityLow = 'low';
  static const previewQualityMedium = 'medium';
  static const previewQualityHigh = 'high';

  /// Fresh installs default to medium: keep the historical default (the
  /// host-advertised preview params) unless the user opts into another tier.
  /// Unknown stored values (future tiers, corrupt prefs) degrade to medium.
  String get previewQuality {
    final v = _prefs.getString(_kPreviewQuality);
    if (v != null &&
        (v == previewQualityUltraLow ||
            v == previewQualityLow ||
            v == previewQualityMedium ||
            v == previewQualityHigh)) {
      return v;
    }
    return previewQualityMedium;
  }

  Future<void> setPreviewQuality(String v) =>
      _prefs.setString(_kPreviewQuality, v);

  /// Stable device identity: REUSED across pairings so re-pairing the same
  /// PC refreshes the token on the SAME host-side device record instead of
  /// accumulating a new one per scan.
  String get deviceId => _prefs.getString(_kDeviceId) ?? '';
  Future<void> setDeviceId(String v) => _prefs.setString(_kDeviceId, v);

  String get deviceName => _prefs.getString(_kDeviceName) ?? 'phone';
  Future<void> setDeviceName(String v) => _prefs.setString(_kDeviceName, v);

  /// Upload limit last advertised by the active receiver (serverInfo).
  int get maxUploadBytes => _limits()?['maxUploadBytes'] ?? 10 * 1024 * 1024;

  Map<String, int>? _limits() {
    final raw = decode(_prefs.getString(_kLimits));
    if (raw == null) return null;
    return {
      if (raw['maxUploadBytes'] != null)
        'maxUploadBytes': (raw['maxUploadBytes'] as num).toInt(),
    };
  }

  Future<void> saveLimits(int maxUploadBytes) => _prefs.setString(
    _kLimits,
    jsonEncode({'maxUploadBytes': maxUploadBytes}),
  );

  /// Tap-to-focus + long-press lock on the viewfinder. Off by default (pure
  /// mode: no focus interaction, plain auto-focus).
  bool get focusEnabled => _prefs.getBool(_kFocusEnabled) ?? false;
  Future<void> setFocusEnabled(bool v) => _prefs.setBool(_kFocusEnabled, v);

  /// Buzz + banner when the PC side asks THIS phone to shoot and upload
  /// (remote shutter — user-fired from the web UI or model-initiated via the
  /// camera tools). ON by default: the phone must speak up when someone else
  /// drives its camera; this toggle is the opt-OUT.
  bool get remoteCaptureAlert => _prefs.getBool(_kRemoteCaptureAlert) ?? true;
  Future<void> setRemoteCaptureAlert(bool v) =>
      _prefs.setBool(_kRemoteCaptureAlert, v);

  /// Pause after the camera is WOKEN by a remote shutter before taking the
  /// shot: a freshly-initialized camera hasn't converged auto-focus yet, so
  /// an instant capture comes out blurry (0 = shoot immediately). Applies to
  /// every PC-initiated capture — the web-UI shutter and the model's
  /// phone_take_photo alike. Whitelisted steps only (Settings UI).
  static const wakeFocusSteps = [0, 800, 1500, 3000];
  int get wakeFocusDelayMs {
    final v = _prefs.getInt(_kWakeFocusDelayMs) ?? 1500;
    return wakeFocusSteps.contains(v) ? v : 1500;
  }

  Future<void> setWakeFocusDelayMs(int v) =>
      _prefs.setInt(_kWakeFocusDelayMs, wakeFocusSteps.contains(v) ? v : 1500);

  /// Auto-select an available paired receiver when the current one becomes
  /// unreachable. Off by default; the user opts in from Settings.
  bool get autoSelect => _prefs.getBool(_kAutoSelect) ?? false;
  Future<void> setAutoSelect(bool v) => _prefs.setBool(_kAutoSelect, v);

  /// 「工作(Beta)」开关. The work tab mounts live when this flips on (no app
  /// restart needed — HomeScreen rebuilds on the settings onChanged callback)
  /// and unmounts with it, tearing the work socket down with the tab.
  ///
  /// 1.2.0 起默认开启:未落盘(=从未手动关过)即视为已启用,启动直接挂载
  /// 工作页,不再要求先去设置里手动 opt-in;显式关过的用户保持关闭。
  bool get workBetaEnabled => _prefs.getBool(_kWorkBeta) ?? true;
  Future<void> setWorkBetaEnabled(bool v) => _prefs.setBool(_kWorkBeta, v);

  // ── 新建会话方式与默认 Agent 模式 ──────────────────────────────────────────
  // String enum 保持 prefs 可读；缺省 ask/standard 与旧版加号行为一致，
  // 因此不需要迁移标记。非法值在读写两侧都退化，避免脏数据阻断新建会话。
  static const _kWorkNewSessionMode = 'lens.workNewSessionMode';
  static const _kWorkDefaultPreset = 'lens.workDefaultPreset';
  static const workNewSessionAsk = 'ask';
  static const workNewSessionDirect = 'direct';
  static const workPresetStandard = 'standard';
  static const workPresetPtc = 'ptc';
  static const workPresetMinimal = 'minimal';
  static const workPresetCordis = 'cordis';

  static const workDefaultPresets = <String>[
    workPresetStandard,
    workPresetPtc,
    workPresetMinimal,
    workPresetCordis,
  ];

  /// ask = 点击加号先选模式（默认，兼容旧行为）；direct = 直接用默认模式。
  String get workNewSessionMode {
    final v = _prefs.getString(_kWorkNewSessionMode);
    return v == workNewSessionDirect ? workNewSessionDirect : workNewSessionAsk;
  }

  Future<void> setWorkNewSessionMode(String v) => _prefs.setString(
    _kWorkNewSessionMode,
    v == workNewSessionDirect ? workNewSessionDirect : workNewSessionAsk,
  );

  /// 仅 direct 启动方式使用；内置模式 id 与 work_presets.dart / dsh 对齐。
  String get workDefaultPreset {
    final v = _prefs.getString(_kWorkDefaultPreset);
    return workDefaultPresets.contains(v) ? v! : workPresetStandard;
  }

  Future<void> setWorkDefaultPreset(String v) => _prefs.setString(
    _kWorkDefaultPreset,
    workDefaultPresets.contains(v) ? v : workPresetStandard,
  );

  static const _kWorkFontSizeScale = 'lens.workFontSizeScale';

  /// 工作标签页专属文字大小缩放比例: 0.85(小) / 1.0(标准/默认) / 1.15(大) / 1.3(超大)
  double get workFontSizeScale =>
      (_prefs.getDouble(_kWorkFontSizeScale) ?? 1.0).clamp(0.7, 1.6);
  Future<void> setWorkFontSizeScale(double v) =>
      _prefs.setDouble(_kWorkFontSizeScale, v);

  // ── 工作标签页定位条左右位置 ──────────────────────────────────────────────
  // String 枚举（'left'/'right'）保持 prefs 可读，与 themeMode/uploadQuality
  // 同款约定；未知存储值（未来档位、脏数据）一律退化 right。
  static const _kWorkRailSide = 'lens.workRailSide';
  static const workRailSideLeft = 'left';
  static const workRailSideRight = 'right';

  /// 定位条吸附边：默认右侧；显式选择永久生效，非法值退化 right。
  /// 设置键名与枚举值不变——老用户已显式存 'left' 的仍是 left，只有从未
  /// 显式选过的才落到新的默认右，无需迁移。
  String get workRailSide {
    final v = _prefs.getString(_kWorkRailSide);
    if (v == workRailSideLeft) return workRailSideLeft;
    return workRailSideRight;
  }

  /// 白名单写入：非法值按 right 落盘（调用方不必先校验）。
  Future<void> setWorkRailSide(String v) => _prefs.setString(
    _kWorkRailSide,
    v == workRailSideLeft ? workRailSideLeft : workRailSideRight,
  );

  // ── 工作页定位条总开关 & 压缩段裁剪 ────────────────────────────────────────
  static const _kWorkRailEnabled = 'lens.workRailEnabled';
  static const _kWorkRailSkipCompacted = 'lens.workRailSkipCompacted';

  /// 定位条总开关：默认开（老用户行为不变）。关掉后对话页不再渲染贴边定位
  /// 条，连常驻手势命中层一并摘除，纵向拖动全部交还列表滚动。
  bool get workRailEnabled => _prefs.getBool(_kWorkRailEnabled) ?? true;
  Future<void> setWorkRailEnabled(bool v) =>
      _prefs.setBool(_kWorkRailEnabled, v);

  /// 压缩前历史不进定位条：默认开。会话被 /compact 压缩后，压缩之前的回合
  /// 不再生成刻度——那些内容仍在正文里可滚，但定位条不会随反复压缩无限增长。
  /// 关闭后恢复"全部历史都占刻度"的旧行为。
  bool get workRailSkipCompacted =>
      _prefs.getBool(_kWorkRailSkipCompacted) ?? true;
  Future<void> setWorkRailSkipCompacted(bool v) =>
      _prefs.setBool(_kWorkRailSkipCompacted, v);

  // ── 工作页输入区毛玻璃(2026-12-11)──────────────────────────────────────
  static const _kWorkGlassDock = 'lens.workGlassDock';

  /// 输入区毛玻璃：默认开。玻璃走 lightweight shader（standard 档），比
  /// BackdropFilter 便宜；仍嫌费电/掉帧的机器可在设置里关掉，退回 1.2.4 的
  /// 不透明圆角卡。
  bool get workGlassDock => _prefs.getBool(_kWorkGlassDock) ?? true;
  Future<void> setWorkGlassDock(bool v) => _prefs.setBool(_kWorkGlassDock, v);

  // 玻璃外观参数(工作 → 输入区外观):透明度 / 底色档位 / 旧明暗数值。
  // 透明度存 0..1 原始值，getter 带默认——偏冷、略暗的灰白，不是纯白
  // (纯白在深色背景上会显得"发飘")。
  static const _kWorkGlassTintAlpha = 'lens.workGlassTintAlpha';
  static const _kWorkGlassTintLightness = 'lens.workGlassTintLightness';
  static const _kWorkGlassTintMode = 'lens.workGlassTintMode';

  double get workGlassTintAlpha =>
      _prefs.getDouble(_kWorkGlassTintAlpha) ?? 0.14;
  Future<void> setWorkGlassTintAlpha(double v) =>
      _prefs.setDouble(_kWorkGlassTintAlpha, v.clamp(0.02, 0.60));

  /// 底色档位三态：白 / 黑 / 自动。自动 = 跟随主题亮度（浅色模式用白、
  /// 深色模式用黑）；主设置「跟随系统」时主题亮度本身随系统走，所以自动
  /// 档天然跟随系统，无需额外监听。
  static const workGlassTintAuto = 'auto';
  static const workGlassTintWhite = 'white';
  static const workGlassTintBlack = 'black';
  static const _workGlassTintModes = {
    workGlassTintAuto,
    workGlassTintWhite,
    workGlassTintBlack,
  };

  /// 底色档位，默认自动。
  ///
  /// 兼容迁移（2026-12-11 加第三档「自动」之前只有白/黑两档，落盘的是
  /// lightness 数值而不是档位字符串）：
  /// 1. prefs 有显式且合法的 mode → 用它；
  /// 2. 没有 mode、但存过旧 lightness（用户以前明确点过白/黑）→ 按
  ///    0.88 = 白、0.10 = 黑反推；
  /// 3. 两者都没有（新装 / 从未选过）→ 自动。
  String get workGlassTintMode {
    final stored = _prefs.getString(_kWorkGlassTintMode);
    if (stored != null && _workGlassTintModes.contains(stored)) {
      return stored;
    }
    final lightness = _prefs.getDouble(_kWorkGlassTintLightness);
    if (lightness != null) {
      return lightness >= 0.5 ? workGlassTintWhite : workGlassTintBlack;
    }
    return workGlassTintAuto;
  }

  /// 写入底色档位。只接受三个合法值，非法值静默降级为自动（不抛异常，
  /// 脏数据不能让设置页崩掉）。
  Future<void> setWorkGlassTintMode(String v) => _prefs.setString(
    _kWorkGlassTintMode,
    _workGlassTintModes.contains(v) ? v : workGlassTintAuto,
  );

  /// 旧字段，仅兼容：白/黑两档时代的 lightness 数值（0.88 = 白，0.10 = 黑）。
  /// 新版以 [workGlassTintMode] 为准；本字段只在设置页点白/黑时双写，
  /// 供旧版 App 降级运行时仍显示原来的白/黑。
  double get workGlassTintLightness =>
      _prefs.getDouble(_kWorkGlassTintLightness) ?? 0.88;
  Future<void> setWorkGlassTintLightness(double v) =>
      _prefs.setDouble(_kWorkGlassTintLightness, v.clamp(0.0, 1.0));

  // ── 提醒与后台 (Settings → 提醒与后台; A6) ─────────────────────────────────
  // 四个偏好各管一件事：
  //   backgroundActivityEnabled — 离开 App 是否保持连接（Android 前台服务）；
  //   notifySessionDone          — 会话完成时是否发通知栏提醒；
  //   notifySilentInForeground   — 前台时不提醒（默认开，见契约 #5）；
  //   notifySoundUri             — null=系统默认，''=静音，其它=铃声 Uri。
  // bool 项未落盘一律按默认值；通知铃声串不校验内容（Uri 形态由系统解析）。
  static const _kBackgroundActivity = 'lens.backgroundActivity';
  static const _kNotifySessionDone = 'lens.notifySessionDone';
  static const _kNotifySilentInForeground = 'lens.notifySilentInForeground';
  static const _kNotifySoundUri = 'lens.notifySoundUri';
  /// 旧键（2026-12-06 的「前台也提醒」）：语义与新键相反，只用于读迁移。
  static const _kLegacyNotifyInForeground = 'lens.notifyInForeground';

  /// 后台活动总开关：默认关（老行为——离开 App 即断连）。开启后由
  /// BackgroundService 拉起前台服务，退后台仍维持工作页连接与处理。
  /// 读取用 `_prefs.get` + 类型判断：脏数据（历史遗留/外部写入的类型错误）
  /// 退化为默认值，而不是让 SharedPreferences 的强转抛异常。
  bool get backgroundActivityEnabled {
    final v = _prefs.get(_kBackgroundActivity);
    return v is bool ? v : false;
  }
  Future<void> setBackgroundActivityEnabled(bool v) =>
      _prefs.setBool(_kBackgroundActivity, v);

  /// 消息提醒总开关：默认开（用户要求任何会话完成都提醒，只是默认仅
  /// 后台发；前台是否也发由 notifySilentInForeground 控制）。
  bool get notifySessionDone {
    final v = _prefs.get(_kNotifySessionDone);
    return v is bool ? v : true;
  }
  Future<void> setNotifySessionDone(bool v) =>
      _prefs.setBool(_kNotifySessionDone, v);

  /// 前台时不提醒：默认开（true）——App 正在前台时默认不弹通知，避免打断。
  ///
  /// 2026-12-06 起的旧键 `lens.notifyInForeground`（「前台也提醒」，默认关）
  /// 语义与本键正好相反。为不改变老用户的实际行为，只做**读取迁移**：
  /// 新键已落盘 → 用新键；否则旧键存在 → 取反（老用户没动过 = 前台不提醒
  /// = true，与新默认值一致；老用户显式开了「前台也提醒」→ false）；
  /// 两个都没有 → 默认 true。旧键在读取后即删除，避免下次再取反回来。
  bool get notifySilentInForeground {
    final v = _prefs.get(_kNotifySilentInForeground);
    if (v is bool) return v;
    final legacy = _prefs.get(_kLegacyNotifyInForeground);
    if (legacy is bool) {
      // 迁移即定稿：删旧键、写新键，之后读写只有一套语义。
      unawaited(_prefs.setBool(_kNotifySilentInForeground, !legacy));
      unawaited(_prefs.remove(_kLegacyNotifyInForeground));
      return !legacy;
    }
    return true;
  }

  Future<void> setNotifySilentInForeground(bool v) async {
    // 旧键必须清掉：否则它会在下次读取时把新值取反覆盖回去。
    if (_prefs.containsKey(_kLegacyNotifyInForeground)) {
      await _prefs.remove(_kLegacyNotifyInForeground);
    }
    await _prefs.setBool(_kNotifySilentInForeground, v);
  }

  /// 提醒铃声：null=系统默认；''=静音；其它为系统铃声选择器返回的 Uri。
  String? get notifySoundUri {
    final v = _prefs.get(_kNotifySoundUri);
    return v is String ? v : null;
  }
  Future<void> setNotifySoundUri(String? v) =>
      v == null ? _prefs.remove(_kNotifySoundUri) : _prefs.setString(_kNotifySoundUri, v);

  // ── theme mode (Settings → 显示; R6 浅色模式三档) ──────────────────────────
  // String enum ('system'/'light'/'dark') so prefs stay human-readable, same
  // convention as historyMode/uploadQuality. Unknown stored values (future
  // tiers, corrupt prefs) degrade to system. MaterialApp reads the live value
  // through the globalThemeMode notifier (core/global_link.dart), which is
  // seeded here in main() and dual-written on every change.
  static const _kThemeMode = 'lens.themeMode';
  static const themeSystem = 'system';
  static const themeDark = 'dark';
  static const themeLight = 'light';

  /// Fresh installs default to system (follow the OS). An explicit choice is
  /// honoured forever once written; unknown values degrade to system.
  String get themeMode {
    final v = _prefs.getString(_kThemeMode);
    if (v != null && (v == themeDark || v == themeLight || v == themeSystem)) {
      return v;
    }
    return themeSystem;
  }

  Future<void> setThemeMode(String v) => _prefs.setString(_kThemeMode, v);

  // ── global wallpaper (Settings → 壁纸; B 批基础设施) ──────────────────────
  // The cropped/encoded JPEG lives in a fixed file under the app documents
  // dir (`wallpaper/wallpaper.jpg`, see core/wallpaper.dart); prefs only
  // remembers its absolute path. A null path = no wallpaper. MaterialApp's
  // AppBackdrop (ui/app_backdrop.dart) reads the live value through
  // globalWallpaperPath, seeded in main() and dual-written on every change.
  static const _kWallpaperPath = 'lens.wallpaperPath';
  static const _kWallpaperDim = 'lens.wallpaperDim';

  /// Absolute path of the installed wallpaper JPEG, or null when unset.
  /// Callers that paint the wallpaper should still verify the file exists —
  /// a stale path (user cleared app data / file deleted) must degrade to the
  /// plain theme background.
  String? get wallpaperPath {
    final v = _prefs.getString(_kWallpaperPath);
    return (v == null || v.isEmpty) ? null : v;
  }

  Future<void> setWallpaperPath(String? v) => v == null
      ? _prefs.remove(_kWallpaperPath)
      : _prefs.setString(_kWallpaperPath, v);

  /// Black scrim over the wallpaper, 0..0.7. Default 0.50 keeps text legible
  /// on busy photos (2026-12-12 用户要求从 0.25 调到 50%); 0 = raw image,
  /// 0.7 = nearly dark. 只影响从没动过滑条的用户——已存的值原样保留。
  static const double wallpaperDimDefault = 0.50;

  double get wallpaperDim {
    final v = _prefs.getDouble(_kWallpaperDim);
    if (v == null || v.isNaN) return wallpaperDimDefault;
    return v.clamp(0.0, 0.7);
  }

  Future<void> setWallpaperDim(double v) =>
      _prefs.setDouble(_kWallpaperDim, v.clamp(0.0, 0.7));

  /// Default crop frame = a box of this fraction of the image, centered
  /// (1.0 → the whole image; 1.2.3 起手柄贴边也能拖，不再需要留边)。
  double get defaultCropRatio {
    final stored = _prefs.getDouble(_kCropRatio);
    if (stored == null) return 1.0;
    // 一次性迁移：旧版滑块上限 0.9，存量值几乎都是被迫妥协的默认值。
    if (!(_prefs.getBool(_kCropRatioMigrated) ?? false) && stored <= 0.9) {
      return 1.0;
    }
    return stored.clamp(0.2, 1.0);
  }

  Future<void> setDefaultCropRatio(double v) async {
    await _prefs.setDouble(_kCropRatio, v.clamp(0.2, 1.0));
    await _prefs.setBool(_kCropRatioMigrated, true);
  }

  // 1.2.3: 手柄尺寸固定为 crop_screen.dart 内的常量，旧 `lens.handleSize`
  // 配置不再读取（保留在 prefs 里无害）。

  // ── camera idle auto-off (heat management) ────────────────────────────────
  // Minutes without a capture before the viewfinder shuts the camera (and the
  // preview stream) down. 0 = never; the viewfinder re-opens on the next
  // shutter / 启动预览 tap.
  static const _kCameraIdleMin = 'lens.cameraIdleTimeoutMin';
  int get cameraIdleTimeoutMin => _prefs.getInt(_kCameraIdleMin) ?? 5;
  Future<void> setCameraIdleTimeoutMin(int v) =>
      _prefs.setInt(_kCameraIdleMin, v);

  // ── update availability (startup check result → Settings amber badge) ────
  static const _kUpdateAvailable = 'lens.updateAvailable';
  bool get updateAvailable => _prefs.getBool(_kUpdateAvailable) ?? false;
  Future<void> setUpdateAvailable(bool v) =>
      _prefs.setBool(_kUpdateAvailable, v);

  // ── update-dialog "ignore today" ─────────────────────────────────────────
  // The date (yyyy-mm-dd, local) the user last tapped 今日忽略. While it equals
  // TODAY the STARTUP check stays silent (the badge still lights; a MANUAL
  // 检查更新 always shows the dialog). Any later day the dialog returns.
  static const _kUpdateSnoozedOn = 'lens.updateSnoozedOn';
  bool get updateSnoozedToday =>
      _prefs.getString(_kUpdateSnoozedOn) == _todayKey();
  Future<void> snoozeUpdateForToday() =>
      _prefs.setString(_kUpdateSnoozedOn, _todayKey());

  static String _todayKey() {
    final n = DateTime.now();
    return '${n.year.toString().padLeft(4, '0')}-'
        '${n.month.toString().padLeft(2, '0')}-'
        '${n.day.toString().padLeft(2, '0')}';
  }

  // ── history auto-clean ────────────────────────────────────────────────────
  // Periodic wipe of send history (records + archived images). Pairing and
  // connection memories are NEVER touched — only the lens.history blob.
  static const _kHistoryAutoClean = 'lens.historyAutoClean';
  static const _kHistoryLastCleanAt = 'lens.historyLastCleanAt';
  static const historyCleanOff = 'off';
  static const historyCleanStartup = 'startup';
  static const historyCleanDaily = 'daily';
  static const historyCleanWeekly = 'weekly';
  static const historyCleanMonthly = 'monthly';
  String get historyAutoClean =>
      _prefs.getString(_kHistoryAutoClean) ?? historyCleanOff;

  /// Persist the mode; periodic modes start counting from NOW so the first
  /// wipe lands one full period later (not instantly).
  Future<void> setHistoryAutoClean(String v) async {
    await _prefs.setString(_kHistoryAutoClean, v);
    if (v != historyCleanOff) {
      await _prefs.setInt(
        _kHistoryLastCleanAt,
        DateTime.now().millisecondsSinceEpoch,
      );
    }
  }

  int get historyLastCleanAt => _prefs.getInt(_kHistoryLastCleanAt) ?? 0;
  Future<void> setHistoryLastCleanAt(int v) =>
      _prefs.setInt(_kHistoryLastCleanAt, v);

  /// Run at app start: wipe send history when the selected period is due.
  Future<void> maybeAutoCleanHistory() async {
    final mode = historyAutoClean;
    if (mode == historyCleanOff) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    var due = mode == historyCleanStartup;
    if (!due) {
      const day = 24 * 60 * 60 * 1000;
      final interval = switch (mode) {
        historyCleanDaily => day,
        historyCleanWeekly => 7 * day,
        historyCleanMonthly => 30 * day,
        _ => 0,
      };
      due = interval > 0 && now - historyLastCleanAt >= interval;
    }
    if (!due) return;
    await clearHistory();
    await setHistoryLastCleanAt(now);
  }

  final SharedPreferences _prefs;
  LensStore(this._prefs) {
    _migrateLegacy();
  }

  // ── paired receivers ────────────────────────────────────────────────────

  List<PairedServer> servers() {
    final raw = _prefs.getString(_kServers);
    if (raw == null || raw.isEmpty) return [];
    try {
      final list = jsonDecode(raw) as List;
      return list
          .map(
            (e) => PairedServer.fromJson(Map<String, dynamic>.from(e as Map)),
          )
          .whereType<PairedServer>()
          .toList();
    } catch (_) {
      return [];
    }
  }

  PairedServer? get server {
    final active = _prefs.getString(_kActive);
    final all = servers();
    return all.firstWhereOrNull((s) => s.id == active) ??
        (all.isNotEmpty ? all.first : null);
  }

  /// Register a freshly paired receiver and make it active. Records for the
  /// same host:port are replaced — re-pairing must not pile up dead-token
  /// duplicates of the same PC.
  ///
  /// The dedup key is host:port ONLY: every record's deviceId field reuses
  /// the one global device identity (pair_screen.dart), so the old id-match
  /// clause wiped the ENTIRE record list on every re-pair. A replacement
  /// keeps the old record's id (a token refresh must not flip main.dart's
  /// `ValueKey('view-${server.id}')` nor the stored active pointer); only a
  /// brand-new host:port mints a fresh unique record id. Legacy blobs whose
  /// single record carries id == deviceId stay readable as-is (no migration).
  Future<void> addServer(PairedServer s) async {
    final all = servers();
    final idx = all.indexWhere((x) => x.host == s.host && x.port == s.port);
    final PairedServer stored;
    if (idx >= 0) {
      stored = PairedServer(
        id: all[idx].id, // keep the old record id — see doc above
        name: s.name,
        host: s.host,
        port: s.port,
        deviceId: s.deviceId,
        deviceName: s.deviceName,
        deviceModel: s.deviceModel,
        token: s.token,
      );
      all[idx] = stored;
    } else {
      stored = PairedServer(
        id: const Uuid().v4(),
        name: s.name,
        host: s.host,
        port: s.port,
        deviceId: s.deviceId,
        deviceName: s.deviceName,
        deviceModel: s.deviceModel,
        token: s.token,
      );
      all.add(stored);
    }
    await _prefs.setString(
      _kServers,
      jsonEncode(all.map((e) => e.toJson()).toList()),
    );
    await _prefs.setString(_kActive, stored.id);
  }

  Future<void> removeServer(String id) async {
    final all = servers()..removeWhere((s) => s.id == id);
    await _prefs.setString(
      _kServers,
      jsonEncode(all.map((e) => e.toJson()).toList()),
    );
    if (_prefs.getString(_kActive) == id) {
      await _prefs.setString(_kActive, all.isNotEmpty ? all.first.id : '');
    }
  }

  Future<void> renameServer(String id, String name) async {
    final all = servers();
    for (final s in all) {
      if (s.id == id) s.name = name;
    }
    await _prefs.setString(
      _kServers,
      jsonEncode(all.map((e) => e.toJson()).toList()),
    );
  }

  /// Update the stored port of a paired receiver (port-fallback rescan hit).
  /// Same in-place rewrite as [renameServer] — do NOT route through
  /// [addServer]: its dedup key includes host+port, so re-adding would
  /// strand the old dead-port record. When the display name is still the
  /// pairing default ("host:port"), refresh it so the settings list shows
  /// the live port.
  Future<void> updateServerPort(String id, int port) async {
    final all = servers();
    for (final s in all) {
      if (s.id != id) continue;
      final defaultedName = s.name == '${s.host}:${s.port}';
      s.port = port;
      if (defaultedName) s.name = '${s.host}:$port';
    }
    await _prefs.setString(
      _kServers,
      jsonEncode(all.map((e) => e.toJson()).toList()),
    );
  }

  Future<void> setActive(String id) => _prefs.setString(_kActive, id);

  /// Legacy single-server key → list + active pointer.
  void _migrateLegacy() {
    if (_prefs.containsKey(_kServers)) return;
    final legacy = PairedServer.fromJson(
      decode(_prefs.getString(_kLegacyServer)),
    );
    if (legacy == null) return;
    _prefs.setString(_kServers, jsonEncode([legacy.toJson()]));
    _prefs.setString(_kActive, legacy.id);
    _prefs.remove(_kLegacyServer);
  }

  // ── history ─────────────────────────────────────────────────────────────

  // Preview parameters last advertised by the active receiver (serverInfo).
  // Fallbacks mirror the host's own defaults (config.ts) so a missing field
  // degrades to the same values the receiver would have sent.
  Map<String, int> get previewParams {
    final raw = decode(_prefs.getString(_kPreviewParams));
    return {
      'maxShort': (raw?['maxShort'] as num?)?.toInt() ?? 480,
      'maxLong': (raw?['maxLong'] as num?)?.toInt() ?? 854,
      'fps': (raw?['fps'] as num?)?.toInt() ?? 10,
      'quality': (raw?['quality'] as num?)?.toInt() ?? 70,
    };
  }

  Future<void> savePreviewParams(Map<String, int> p) =>
      _prefs.setString(_kPreviewParams, jsonEncode(p));

  // ── history ─────────────────────────────────────────────────────────────

  static const historyUploadOnly = 'uploadOnly';
  static const historyKeepImage = 'keepImage';
  static const historyNoTrace = 'noTrace';

  String get historyMode =>
      _prefs.getString(_kHistoryMode) ?? historyUploadOnly;
  Future<void> setHistoryMode(String mode) async {
    await _prefs.setString(_kHistoryMode, mode);
    // switching AWAY from keepImage must clear what keepImage already parked
    // on disk — otherwise "已关闭图片留档" left every existing photo right
    // where it was and the app kept growing with the setting off
    if (mode == historyKeepImage) return;
    if (mode == historyNoTrace) {
      await clearHistory(); // "不留任何痕迹" covers the existing rows too
      return;
    }
    // uploadOnly: keep the rows (they are the delivery log), drop the images
    final items = history;
    var changed = false;
    for (final it in items) {
      final p = it['imagePath'] as String?;
      if (p != null && p.isNotEmpty) {
        it['imagePath'] = null;
        changed = true;
        File(p).delete().ignore();
      }
    }
    if (changed) {
      await _prefs.setString(_kHistory, jsonEncode({'items': items}));
    }
  }

  List<Map<String, dynamic>> get history {
    final raw = decode(_prefs.getString(_kHistory));
    return (raw?['items'] as List?)
            ?.map((e) => Map<String, dynamic>.from(e as Map))
            .toList() ??
        [];
  }

  /// Stable per-entry key: entries written before ids existed fall back to a
  /// content fingerprint.
  static String historyKey(Map<String, dynamic> item) =>
      item['id'] as String? ?? '${item['at']}|${item['name']}|${item['bytes']}';

  Future<void> addHistory(Map<String, dynamic> item) async {
    // unique id so multi-select stays correct while remote captures insert
    // new rows concurrently (indices would drift)
    item['id'] ??= '${DateTime.now().microsecondsSinceEpoch}';
    final items = history..insert(0, item);
    if (items.length > 200) {
      // delete the evicted rows' archived images FIRST: dropping only the
      // JSON rows orphaned the files — nothing could ever reach them again
      // (the 200-cap hid them from every cleanup path), so keepImage slowly
      // filled the disk with invisible photos
      for (final evicted in items.sublist(200)) {
        _deleteArchivedQuietly(evicted);
      }
      items.removeRange(200, items.length);
    }
    await _prefs.setString(_kHistory, jsonEncode({'items': items}));
  }

  /// Delete the entries matching [keys] (see [historyKey]); removes their
  /// archived image files too.
  Future<void> removeHistory(Set<String> keys) async {
    final items = history;
    final kept = <Map<String, dynamic>>[];
    final doomed = <Map<String, dynamic>>[];
    for (final it in items) {
      if (keys.contains(historyKey(it))) {
        doomed.add(it);
      } else {
        kept.add(it);
      }
    }
    // persist FIRST, delete files after: the old order (await file deletes
    // between read and write) let a concurrently finishing upload re-insert
    // a row that our stale snapshot then overwrote away
    await _prefs.setString(_kHistory, jsonEncode({'items': kept}));
    for (final it in doomed) {
      _deleteArchivedQuietly(it);
    }
  }

  /// Delete every entry (and its archived images).
  Future<void> clearHistory() async {
    final items = history;
    await _prefs.setString(_kHistory, jsonEncode({'items': []}));
    for (final it in items) {
      _deleteArchivedQuietly(it);
    }
  }

  /// Fire-and-forget archive cleanup: one undeletable file (locked, already
  /// gone) must never abort the loop and strand the rest.
  void _deleteArchivedQuietly(Map<String, dynamic> item) {
    final p = item['imagePath'] as String?;
    if (p == null || p.isEmpty) return;
    File(p).delete().ignore();
  }

  // ── work downloads ────────────────────────────────────────────────────────
  static const _kWorkDownloads = 'lens.workDownloads';
  // decoded-list cache keyed by globalWorkDownloadsVersion: the file sheet
  // used to call isWorkFileDownloaded/getDownloadedLocalPath per ROW on every
  // build, each re-decoding the whole persisted JSON (O(n²) with 100 files)
  List<WorkDownloadItem>? _workDownloadsCache;
  int _workDownloadsCacheVersion = -1;

  List<WorkDownloadItem> workDownloads() {
    final cached = _workDownloadsCache;
    if (cached != null &&
        _workDownloadsCacheVersion == globalWorkDownloadsVersion.value) {
      return cached;
    }
    final raw = _prefs.getString(_kWorkDownloads);
    if (raw == null || raw.isEmpty) {
      _workDownloadsCache = [];
    } else {
      try {
        final list = jsonDecode(raw) as List;
        final decoded = list
            .map(
              (e) => WorkDownloadItem.fromJson(
                Map<String, dynamic>.from(e as Map),
              ),
            )
            .toList();
        final alive = decoded
            .where((e) => e.id.isNotEmpty && File(e.localPath).existsSync())
            .toList();
        _workDownloadsCache = alive;
        if (alive.length < decoded.length) {
          // dead records (files deleted outside the app) used to be filtered
          // out of the cache on every read while the persisted JSON grew
          // forever — write the survivors back once, right here
          _prefs
              .setString(
                _kWorkDownloads,
                jsonEncode(alive.map((e) => e.toJson()).toList()),
              )
              .ignore();
        }
      } catch (_) {
        _workDownloadsCache = [];
      }
    }
    _workDownloadsCacheVersion = globalWorkDownloadsVersion.value;
    return _workDownloadsCache!;
  }

  Future<void> addWorkDownload(WorkDownloadItem item) async {
    final list = workDownloads()
      ..removeWhere(
        (x) =>
            x.id == item.id ||
            (x.workspace == item.workspace && x.remotePath == item.remotePath),
      );
    list.insert(0, item);
    await _prefs.setString(
      _kWorkDownloads,
      jsonEncode(list.map((e) => e.toJson()).toList()),
    );
    globalWorkDownloadsVersion.value++;
  }

  Future<void> removeWorkDownload(String id) async {
    final list = workDownloads();
    final item = list.firstWhereOrNull((x) => x.id == id);
    if (item != null) {
      try {
        final f = File(item.localPath);
        if (f.existsSync()) f.deleteSync();
      } catch (_) {}
    }
    list.removeWhere((x) => x.id == id);
    await _prefs.setString(
      _kWorkDownloads,
      jsonEncode(list.map((e) => e.toJson()).toList()),
    );
    globalWorkDownloadsVersion.value++;
  }

  /// 批量删除下载记录与本机文件（历史页每个工作区折叠组单独删除）。
  /// 一次写盘 + 一次 version bump，避免循环调用 [removeWorkDownload] 造成
  /// N 次全量 JSON 覆写。单文件 IO 失败沿用单删的容错语义（跳过文件、
  /// 记录仍移除）。返回真正删除的记录数。
  Future<int> removeWorkDownloads(Iterable<String> ids) async {
    final idSet = ids.toSet();
    if (idSet.isEmpty) return 0;
    final list = workDownloads();
    final doomed = list.where((x) => idSet.contains(x.id)).toList();
    if (doomed.isEmpty) return 0;
    for (final item in doomed) {
      try {
        final f = File(item.localPath);
        if (f.existsSync()) f.deleteSync();
      } catch (_) {}
    }
    list.removeWhere((x) => idSet.contains(x.id));
    await _prefs.setString(
      _kWorkDownloads,
      jsonEncode(list.map((e) => e.toJson()).toList()),
    );
    globalWorkDownloadsVersion.value++;
    return doomed.length;
  }

  Future<void> clearWorkDownloads() async {
    final list = workDownloads();
    for (final item in list) {
      try {
        final f = File(item.localPath);
        if (f.existsSync()) f.deleteSync();
      } catch (_) {}
    }
    await _prefs.remove(_kWorkDownloads);
    globalWorkDownloadsVersion.value++;
  }

  bool isWorkFileDownloaded(String workspace, String remotePath) {
    final list = workDownloads();
    final it = list.firstWhereOrNull(
      (x) => x.workspace == workspace && x.remotePath == remotePath,
    );
    if (it == null) return false;
    if (!File(it.localPath).existsSync()) {
      removeWorkDownload(it.id).ignore();
      return false;
    }
    return true;
  }

  String? getDownloadedLocalPath(String workspace, String remotePath) {
    final list = workDownloads();
    final it = list.firstWhereOrNull(
      (x) => x.workspace == workspace && x.remotePath == remotePath,
    );
    if (it == null) return null;
    if (!File(it.localPath).existsSync()) {
      removeWorkDownload(it.id).ignore();
      return null;
    }
    return it.localPath;
  }

  /// 只读查一条下载记录（sync-B）：走 [workDownloads] 的版本键缓存与内存
  /// 副本，无惰性清除、无删除路径——isWorkFileDownloaded/
  /// getDownloadedLocalPath 会顺手 removeWorkDownload 死记录，这里刻意不：
  /// 过期判定是读语义，不应有删除副作用。
  WorkDownloadItem? getWorkDownload(String workspace, String remotePath) {
    final list = workDownloads();
    return list.firstWhereOrNull(
      (x) => x.workspace == workspace && x.remotePath == remotePath,
    );
  }

  /// 已过期判定（1.2.2 起双口径）：远端 size 或 mtime 与下载记录不一致。
  ///
  /// size：双侧已知且不相等。记录 size 从 v1.1.6 起每条必写真值
  /// （work_store downloadFile 的 totalBytes），size==0 仅空文件——按拍板
  /// 0=未知保守执行：任一侧未知（记录不存在 / size==0 / 远端 size null）
  /// 一律不标记。
  /// mtime（1.2.2）：host file_list/file_search 起回 mtimeMs，下载时一并
  /// 记录；只有「记录与远端 both known」才比较——旧记录（无 remoteMtimeMs）
  /// 与旧 host（不回 mtime）都会退化为 size-only，零 JSON 迁移、零误报。
  /// 同大小改写就靠这条检出（批量「增量更新」只挑 stale 项，不重复下载）。
  /// 重新下载必须用户点击触发（不做自动重下、不 prune 记录）。
  bool isWorkFileStale(
    String workspace,
    String remotePath,
    int? remoteSize, {
    int? remoteMtimeMs,
  }) {
    final it = getWorkDownload(workspace, remotePath);
    if (it == null) return false;
    final sizeDiff = it.size > 0 && remoteSize != null && remoteSize != it.size;
    final mtimeDiff =
        it.remoteMtimeMs != null &&
        remoteMtimeMs != null &&
        remoteMtimeMs != it.remoteMtimeMs;
    return sizeDiff || mtimeDiff;
  }

  // ── work session-list group fold memory（B1，跨启动）──────────────────────
  /// 组键 → 手动展开/收起（bool）。detach 不清、不随会话走——键是
  /// normPath 组键（WorkStore.normPath），跨启动记忆由本 prefs 键承担。
  /// 无缓存：读每 attach 一次走 WorkStore 内存副本，写每 tap 一次。
  static const _kWorkGroupExpand = 'lens.workGroupExpand';

  /// Decoded fold overrides（坏 JSON 退化 {}，照 workDownloads 的 try/catch
  /// 风格——绝不因脏数据抛异常）。
  Map<String, bool> get workGroupExpand {
    final raw = _prefs.getString(_kWorkGroupExpand);
    if (raw == null || raw.isEmpty) return {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return decoded.map((k, v) => MapEntry(k.toString(), v == true));
      }
      return {};
    } catch (_) {
      return {};
    }
  }

  /// 读-改-写整体 JSON（键空间小，整体覆写足够）。
  Future<void> setWorkGroupExpanded(String key, bool expanded) async {
    final current = workGroupExpand;
    current[key] = expanded;
    await _prefs.setString(_kWorkGroupExpand, jsonEncode(current));
  }

  static Map<String, dynamic>? decode(String? s) {
    if (s == null || s.isEmpty) return null;
    try {
      return Map<String, dynamic>.from(jsonDecode(s) as Map);
    } catch (_) {
      return null;
    }
  }
}

final ValueNotifier<int> globalWorkDownloadsVersion = ValueNotifier(0);

class WorkDownloadItem {
  final String id;
  final String workspace;
  final String remotePath;
  final String localPath;
  final String fileName;
  final int size;
  final int downloadedAt;

  /// 远端文件 mtime（ms），1.2.2 起随下载记录写入。旧记录/旧 host 为 null
  /// ——[LensStore.isWorkFileStale] 只在双侧已知时才用它判定，不产生误报。
  final int? remoteMtimeMs;

  WorkDownloadItem({
    required this.id,
    required this.workspace,
    required this.remotePath,
    required this.localPath,
    required this.fileName,
    required this.size,
    required this.downloadedAt,
    this.remoteMtimeMs,
  });

  Map<String, dynamic> toJson() => {
    'id': id,
    'workspace': workspace,
    'remotePath': remotePath,
    'localPath': localPath,
    'fileName': fileName,
    'size': size,
    'downloadedAt': downloadedAt,
    if (remoteMtimeMs != null) 'remoteMtimeMs': remoteMtimeMs,
  };

  factory WorkDownloadItem.fromJson(Map<String, dynamic> json) =>
      WorkDownloadItem(
        id: json['id'] as String? ?? '',
        workspace: json['workspace'] as String? ?? '默认工作区',
        remotePath: json['remotePath'] as String? ?? '',
        localPath: json['localPath'] as String? ?? '',
        fileName: json['fileName'] as String? ?? '',
        size: (json['size'] as num?)?.toInt() ?? 0,
        downloadedAt: (json['downloadedAt'] as num?)?.toInt() ?? 0,
        remoteMtimeMs: (json['remoteMtimeMs'] as num?)?.toInt(),
      );
}

extension _FirstWhereOrNull<T> on Iterable<T> {
  T? firstWhereOrNull(bool Function(T) test) {
    for (final e in this) {
      if (test(e)) return e;
    }
    return null;
  }
}
