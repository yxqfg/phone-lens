import 'dart:async';

import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../../core/api.dart';
import '../../core/background_service.dart';
import '../../core/quality_options.dart';
import '../../core/camera_socket.dart';
import '../../core/global_link.dart';
import '../../core/notification_service.dart';
import '../pair/pair_screen.dart';
import '../work/work_glass.dart';
import '../work/work_presets.dart';
import '../work/work_screen.dart' show showNewSessionModeSheet;
import '../work/work_store.dart';
import '../../ui/theme_tokens.dart';
import 'settings_screen.dart' show SectionHeader;
import 'wallpaper_settings_page.dart';

/// The settings screen collapsed into a few entry points; each page here
/// keeps the original tiles and behaviour verbatim, just regrouped.

/// 版本归一化（App 侧本地实现，与 host 的 normalizeVersion 同规则，契约 #8）：
/// 去首尾空白 → 去前导 v/V → 截断 +build → 取前三段 → 非数字按 0 → 补足三段。
/// 这样 "v1.2.3"、"1.2.3+39"、"V1.2" 都归一到 "1.2.3"/"1.2.0"，两端比较不再
/// 因为前缀/构建号误报不一致。
String normalizeVersionLabel(String raw) {
  var s = raw.trim();
  if (s.startsWith('v') || s.startsWith('V')) s = s.substring(1);
  final plus = s.indexOf('+');
  if (plus >= 0) s = s.substring(0, plus);
  final parts = s.split('.');
  final out = <int>[];
  for (var i = 0; i < 3; i++) {
    out.add(i < parts.length ? (int.tryParse(parts[i].trim()) ?? 0) : 0);
  }
  return out.join('.');
}

/// 版本显示：统一 "v"+归一化版本；空值显示 "—"。
String formatVersionLabel(String? raw) {
  if (raw == null || raw.trim().isEmpty) return '—';
  return 'v${normalizeVersionLabel(raw)}';
}

/// 连接与配对 — device list, add-pairing, auto-select fallback.
class ConnectionSettingsPage extends StatefulWidget {
  final LensStore store;
  final VoidCallback onChanged;
  const ConnectionSettingsPage({
    super.key,
    required this.store,
    required this.onChanged,
  });

  @override
  State<ConnectionSettingsPage> createState() => _ConnectionSettingsPageState();
}

class _ConnectionSettingsPageState extends State<ConnectionSettingsPage> {
  final _api = LensApi();
  // Cross-end version consistency: the active receiver's host version (from
  // /status) vs the local App version. Older hosts omit `version` → "—" and
  // no hint (graceful degradation).
  String? _hostVersion;
  String? _appVersion;
  bool _probingVersion = false;
  /// 电脑端 /status 返回的 p2pGuard 状态（旧 host 没有该字段 → null）。
  Map<String, dynamic>? _p2pGuard;

  @override
  void initState() {
    super.initState();
    _loadVersions();
  }

  @override
  void dispose() {
    _api.dispose();
    super.dispose();
  }

  Future<void> _loadVersions() async {
    final s = widget.store.server;
    if (s == null || _probingVersion) return;
    _probingVersion = true;
    try {
      final info = await _api.status(s);
      if (!mounted) return;
      // 1.3.7: 连接经虚拟网卡进来（EasyTier 等）→ 回填记录的「远程(虚拟网)」
      // 标志（手动输入/历史遗留的 10.x 记录也就能显示地球图标 + 标注）。
      if (info['viaVirtual'] == true && !s.virtualNet) {
        await widget.store.markServerVirtual(s.id);
        if (!mounted) return;
      }
      setState(() {
        _hostVersion = info['version'] as String?;
        final g = info['p2pGuard'];
        _p2pGuard = g is Map ? Map<String, dynamic>.from(g) : null;
      });
    } catch (_) {
      if (mounted) {
        setState(() {
          _hostVersion = null;
          _p2pGuard = null;
        });
      }
    } finally {
      _probingVersion = false;
    }
    try {
      final pi = await PackageInfo.fromPlatform();
      if (mounted) setState(() => _appVersion = pi.version);
    } catch (_) {}
  }

  String get _p2pHint {
    var hint = '检测到经中继转发时自动断开；局域网/域名直连不受影响';
    if (!widget.store.p2pOnly) return hint;
    final g = _p2pGuard;
    if (g == null) {
      hint += '\n旧版电脑端不支持此守卫';
    } else if (g['enabled'] == true && g['available'] == false) {
      hint += '\n电脑端未检测到 easytier-cli，暂时无法判断是否中转';
    }
    return hint;
  }

  Future<void> _serverActions(PairedServer s) async {
    final active = widget.store.server?.id == s.id;
    final action = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.check_circle_outline),
              title: Text(active ? '当前活动连接' : '设为活动连接'),
              enabled: !active,
              onTap: () => Navigator.pop(ctx, 'activate'),
            ),
            ListTile(
              leading: const Icon(Icons.edit_outlined),
              title: const Text('重命名'),
              onTap: () => Navigator.pop(ctx, 'rename'),
            ),
            ListTile(
              leading: Icon(
                Icons.delete_outline,
                color: PLColors.of(ctx).danger,
              ),
              title: const Text('删除此配对'),
              onTap: () => Navigator.pop(ctx, 'delete'),
            ),
          ],
        ),
      ),
    );
    if (!mounted || action == null) return;
    if (action == 'activate') {
      await widget.store.setActive(s.id);
      // 活动接收端换了：「工作(Beta)」长连接同步重绑（pop 不触发 main
      // rebuild，WorkScreen.didUpdateWidget 看不到这次切换；attach 幂等）
      WorkStore.instance.attach(widget.store);
    } else if (action == 'rename') {
      if (!mounted) return;
      final ctrl = TextEditingController(text: s.name);
      final name = await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('重命名'),
          content: TextField(
            controller: ctrl,
            autofocus: true,
            decoration: const InputDecoration(hintText: '如:工作电脑'),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
              child: const Text('保存'),
            ),
          ],
        ),
      );
      if (name != null && name.isNotEmpty) {
        await widget.store.renameServer(s.id, name);
      }
    } else if (action == 'delete') {
      if (!mounted) return;
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text('删除配对「${s.name}」?'),
          content: const Text('删除后需要重新扫码才能连接这台电脑。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('删除'),
            ),
          ],
        ),
      );
      if (ok != true) return;
      await widget.store.removeServer(s.id);
    }
    if (mounted) setState(() {});
    widget.onChanged();
  }

  Future<void> _addPairing() async {
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => PairScreen(
          store: widget.store,
          onPaired: () {
            if (mounted) setState(() {});
            widget.onChanged();
          },
        ),
      ),
    );
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final servers = widget.store.servers();
    final activeId = widget.store.server?.id;
    return Scaffold(
      appBar: AppBar(title: const Text('连接与配对')),
      body: ListView(
        children: [
          const SectionHeader('已配对电脑'),
          ValueListenableBuilder<LensLinkState>(
            valueListenable: globalLink,
            builder: (context, link, __) => Column(
              children: [
                for (final s in servers)
                  ListTile(
                    // 1.3.7: 远程/虚拟网记录用地球图标区分普通局域网电脑
                    // （图标＋副标题双标识：远程(未加密)/远程/远程(虚拟网)）
                    leading: Icon(
                      (s.isRemote || s.virtualNet)
                          ? (activeId == s.id
                              ? Icons.public
                              : Icons.public_outlined)
                          : (activeId == s.id
                              ? Icons.computer
                              : Icons.computer_outlined),
                      color: activeId == s.id
                          ? PLColors.of(context).success
                          : null,
                    ),
                    title: Text(s.name),
                    subtitle: Text(
                      '${s.scheme == 'https' ? 'https://' : ''}${s.authority}:${s.port}${s.typeLabel != null ? ' · ${s.typeLabel}' : ''}',
                    ),
                    trailing: activeId == s.id ? linkChip(link) : null,
                    onTap: () => _serverActions(s),
                  ),
                if (activeId != null)
                  Builder(
                    builder: (ctx) {
                      // 归一化后再比较：host 版本可能带 v 前缀/构建号，
                      // App 版本不带，直接字符串比较会误报两端不一致。
                      final mismatch =
                          _hostVersion != null &&
                          _appVersion != null &&
                          normalizeVersionLabel(_hostVersion!) !=
                              normalizeVersionLabel(_appVersion!);
                      return ListTile(
                        dense: true,
                        leading: Icon(
                          mismatch
                              ? Icons.warning_amber_rounded
                              : Icons.verified_user_outlined,
                          size: 20,
                          color: mismatch
                              ? PLColors.of(ctx).warning
                              : PLColors.of(ctx).textTertiary,
                        ),
                        title: Text(
                          '电脑端版本',
                          style: TextStyle(
                            color: mismatch ? PLColors.of(ctx).warning : null,
                          ),
                        ),
                        subtitle: mismatch
                            ? Text(
                                '两端版本不一致,建议两端同时更新',
                                style: TextStyle(
                                  color: PLColors.of(ctx).warning,
                                  fontSize: 11,
                                ),
                              )
                            : null,
                        trailing: Text(
                          formatVersionLabel(_hostVersion),
                          style: TextStyle(
                            color: PLColors.of(ctx).textSecondary,
                          ),
                        ),
                      );
                    },
                  ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: OutlinedButton.icon(
              onPressed: _addPairing,
              icon: const Icon(Icons.qr_code_scanner),
              label: const Text('扫码新增配对'),
            ),
          ),
          const SectionHeader('配对通道'),
          SwitchListTile(
            title: const Text('自动选择可用连接'),
            subtitle: const Text('当前电脑不可达时自动切换到其他已配对电脑'),
            value: widget.store.autoSelect,
            onChanged: (v) async {
              await widget.store.setAutoSelect(v);
              if (mounted) setState(() {});
            },
          ),
          SwitchListTile(
            title: const Text('仅 P2P 直连（避免中转流量）'),
            subtitle: Text(_p2pHint),
            value: widget.store.p2pOnly,
            onChanged: (v) async {
              await widget.store.setP2pOnly(v);
              // 立即重建工作长连接/取景 socket 以套用新策略
              WorkStore.instance.attach(widget.store);
              if (mounted) setState(() {});
              widget.onChanged();
            },
          ),
          SwitchListTile(
            title: const Text('远程连接(实验)'),
            subtitle: const Text('允许扫码/输入远程地址（https 域名、反向代理）'),
            value: widget.store.remoteEnabled,
            onChanged: (v) async {
              await widget.store.setRemoteEnabled(v);
              if (mounted) setState(() {});
            },
          ),
        ],
      ),
    );
  }
}

/// 拍摄与上传 — picture tuning, crop defaults, upload quality.
class CaptureSettingsPage extends StatefulWidget {
  final LensStore store;
  const CaptureSettingsPage({super.key, required this.store});

  @override
  State<CaptureSettingsPage> createState() => _CaptureSettingsPageState();
}

class _CaptureSettingsPageState extends State<CaptureSettingsPage> {
  static const _idleOptions = <int, String>{
    0: '不自动关闭',
    1: '1 分钟',
    5: '5 分钟(推荐)',
    30: '30 分钟',
  };

  static const _wakeFocusOptions = <int, String>{
    0: '直接拍(无等待)',
    800: '0.8 秒',
    1500: '1.5 秒(推荐)',
    3000: '3 秒',
  };

  // 上传画质档位共享 core/quality_options.dart（取景页快捷画质钮同源）；
  // 推流画质仍只属于本页。

  /// 推流画质选项：(存储值, 档位名, 说明)。
  static const _previewQualityOptions = <(String, String, String)>[
    (LensStore.previewQualityUltraLow, '极低', '320P 8fps'),
    (LensStore.previewQualityLow, '低', '480P 10fps'),
    (LensStore.previewQualityMedium, '中(默认)', '640P 10fps'),
    (LensStore.previewQualityHigh, '高', '720P 10fps'),
  ];

  (String, String, String) get _uploadQualityEntry =>
      uploadQualityEntry(widget.store.uploadQuality);

  (String, String, String) get _videoQualityEntry =>
      videoQualityEntry(widget.store.videoQuality);

  (String, String, String) get _previewQualityEntry =>
      _previewQualityOptions.firstWhere(
        (e) => e.$1 == widget.store.previewQuality,
        orElse: () => _previewQualityOptions[2],
      );

  String get _uploadQualityLabel => _uploadQualityEntry.$2;
  String get _uploadQualityHint => _uploadQualityEntry.$3;
  String get _videoQualityLabel => _videoQualityEntry.$2;
  String get _videoQualityHint => _videoQualityEntry.$3;
  String get _previewQualityLabel => _previewQualityEntry.$2;
  String get _previewQualityHint => _previewQualityEntry.$3;

  /// 通用底部弹窗单选：标题 + 每项的档位名/说明，说明文本不丢失。
  Future<String?> _pickQuality({
    required String title,
    required List<(String, String, String)> options,
    required String current,
  }) {
    return showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                child: Text(
                  title,
                  style: const TextStyle(
                    fontWeight: FontWeight.w600,
                    fontSize: 16,
                  ),
                ),
              ),
              for (final e in options)
                ListTile(
                  leading: Icon(
                    current == e.$1
                        ? Icons.check_circle
                        : Icons.radio_button_unchecked,
                    color: current == e.$1
                        ? Theme.of(ctx).colorScheme.primary
                        : null,
                  ),
                  title: Text(
                    e.$2,
                    style: const TextStyle(fontWeight: FontWeight.w500),
                  ),
                  subtitle: Text(e.$3),
                  onTap: () => Navigator.pop(ctx, e.$1),
                ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _pickUploadQuality() async {
    final v = await _pickQuality(
      title: '上传画质',
      options: uploadQualityOptions,
      current: widget.store.uploadQuality,
    );
    if (v == null || v == widget.store.uploadQuality) return;
    await widget.store.setUploadQuality(v);
    if (mounted) setState(() {});
  }

  Future<void> _pickPreviewQuality() async {
    final v = await _pickQuality(
      title: '推流画质',
      options: _previewQualityOptions,
      current: widget.store.previewQuality,
    );
    if (v == null || v == widget.store.previewQuality) return;
    await widget.store.setPreviewQuality(v);
    if (mounted) setState(() {});
  }

  Future<void> _pickVideoQuality() async {
    final v = await _pickQuality(
      title: '视频画质',
      options: videoQualityOptions,
      current: widget.store.videoQuality,
    );
    if (v == null || v == widget.store.videoQuality) return;
    await widget.store.setVideoQuality(v);
    if (mounted) setState(() {});
  }

  String get _wakeFocusLabel =>
      _wakeFocusOptions[widget.store.wakeFocusDelayMs] ??
      '${widget.store.wakeFocusDelayMs} 毫秒';

  Future<void> _pickWakeFocusDelay() async {
    final v = await showModalBottomSheet<int>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.all(14),
              child: Text(
                '唤醒后对焦等待',
                style: TextStyle(fontWeight: FontWeight.w600),
              ),
            ),
            for (final e in _wakeFocusOptions.entries)
              ListTile(
                leading: Icon(
                  widget.store.wakeFocusDelayMs == e.key
                      ? Icons.check_circle
                      : Icons.radio_button_unchecked,
                  color: widget.store.wakeFocusDelayMs == e.key
                      ? Theme.of(ctx).colorScheme.primary
                      : null,
                ),
                title: Text(e.value),
                onTap: () => Navigator.pop(ctx, e.key),
              ),
            const SizedBox(height: 6),
          ],
        ),
      ),
    );
    if (v != null) {
      await widget.store.setWakeFocusDelayMs(v);
      if (mounted) setState(() {});
    }
  }

  String get _idleLabel =>
      _idleOptions[widget.store.cameraIdleTimeoutMin] ??
      '${widget.store.cameraIdleTimeoutMin} 分钟';

  Future<void> _pickIdleTimeout() async {
    final v = await showModalBottomSheet<int>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.all(14),
              child: Text(
                '空闲自动关闭相机',
                style: TextStyle(fontWeight: FontWeight.w600),
              ),
            ),
            for (final e in _idleOptions.entries)
              ListTile(
                leading: Icon(
                  widget.store.cameraIdleTimeoutMin == e.key
                      ? Icons.check_circle
                      : Icons.radio_button_unchecked,
                  color: widget.store.cameraIdleTimeoutMin == e.key
                      ? Theme.of(ctx).colorScheme.primary
                      : null,
                ),
                title: Text(e.value),
                onTap: () => Navigator.pop(ctx, e.key),
              ),
            const SizedBox(height: 6),
          ],
        ),
      ),
    );
    if (v == null) return;
    await widget.store.setCameraIdleTimeoutMin(v);
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('拍摄与上传')),
      body: ListView(
        children: [
          const SectionHeader('相机'),
          ListTile(
            leading: const Icon(Icons.timer_outlined),
            title: const Text('空闲自动关闭相机'),
            subtitle: const Text('长时间无拍摄自动关闭相机;点拍摄键或「启动预览」恢复'),
            trailing: Text(
              _idleLabel,
              style: TextStyle(color: PLColors.of(context).textSecondary),
            ),
            onTap: _pickIdleTimeout,
          ),
          const SectionHeader('画面'),
          SwitchListTile(
            title: const Text('取景对焦'),
            subtitle: const Text('点击对焦、长按锁定;关闭则用自动对焦'),
            value: widget.store.focusEnabled,
            onChanged: (v) async {
              await widget.store.setFocusEnabled(v);
              if (mounted) setState(() {});
            },
          ),
          SwitchListTile(
            title: const Text('拍照提醒'),
            subtitle: const Text('电脑端请求拍照时弹出提醒并震动'),
            value: widget.store.remoteCaptureAlert,
            onChanged: (v) async {
              await widget.store.setRemoteCaptureAlert(v);
              if (mounted) setState(() {});
            },
          ),
          ListTile(
            title: const Text('唤醒后对焦等待'),
            subtitle: const Text('远程唤醒后等对焦收敛再拍,避免糊片;0 为直接拍'),
            trailing: Text(
              _wakeFocusLabel,
              style: TextStyle(color: PLColors.of(context).textSecondary),
            ),
            onTap: _pickWakeFocusDelay,
          ),
          const SectionHeader('裁剪'),
          _buildCropRatioTile(),
          const SectionHeader('上传画质'),
          ListTile(
            leading: const Icon(Icons.photo_size_select_large),
            title: const Text('上传画质'),
            subtitle: Text(_uploadQualityHint),
            trailing: Text(
              _uploadQualityLabel,
              style: TextStyle(color: PLColors.of(context).textSecondary),
            ),
            onTap: _pickUploadQuality,
          ),
          const SectionHeader('视频画质'),
          ListTile(
            leading: const Icon(Icons.videocam_outlined),
            title: const Text('视频画质'),
            subtitle: Text(_videoQualityHint),
            trailing: Text(
              _videoQualityLabel,
              style: TextStyle(color: PLColors.of(context).textSecondary),
            ),
            onTap: _pickVideoQuality,
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Text(
              '控制取景页录像(长按快门 1.5 秒)的分辨率;录像只保存到电脑端保存目录,不会注入对话。',
              style: TextStyle(
                color: PLColors.of(context).textTertiary,
                fontSize: 12,
              ),
            ),
          ),
          const SectionHeader('推流画质'),
          ListTile(
            leading: const Icon(Icons.live_tv),
            title: const Text('推流画质'),
            subtitle: Text(_previewQualityHint),
            trailing: Text(
              _previewQualityLabel,
              style: TextStyle(color: PLColors.of(context).textSecondary),
            ),
            onTap: _pickPreviewQuality,
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Text(
              '仅影响电脑端实时取景,不影响照片画质。',
              style: TextStyle(
                color: PLColors.of(context).textTertiary,
                fontSize: 12,
              ),
            ),
          ),
          // 发送历史从设置一级入口移入「拍摄与上传」,作为其子设置
          // (2026-12-02 用户要求)。
          const SectionHeader('发送历史'),
          ListTile(
            leading: const Icon(Icons.history),
            title: const Text('发送历史'),
            subtitle: Text('当前:${historyModeLabel(widget.store.historyMode)}'),
            trailing: Icon(
              Icons.chevron_right,
              color: PLColors.of(context).textTertiary,
            ),
            onTap: () async {
              await Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => HistorySettingsPage(store: widget.store),
                ),
              );
              // 返回后刷新「当前:…」副标题(子页里可能改过保留方式)
              if (mounted) setState(() {});
            },
          ),
        ],
      ),
    );
  }

  Widget _buildCropRatioTile() {
    final ratio = widget.store.defaultCropRatio;
    return Column(
      children: [
        ListTile(
          leading: const Icon(Icons.crop),
          title: const Text('默认裁剪范围'),
          subtitle: Text('进入裁剪时默认框选的区域比例(${(ratio * 100).round()}%)'),
          trailing: Text(
            '${(ratio * 100).round()}%',
            style: TextStyle(color: PLColors.of(context).textSecondary),
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Slider(
            value: ratio,
            min: 0.2,
            max: 1.0,
            divisions: 16,
            label: '${(ratio * 100).round()}%',
            onChanged: (v) async {
              await widget.store.setDefaultCropRatio(v);
              if (mounted) setState(() {});
            },
          ),
        ),
      ],
    );
  }
}

/// 发送历史 — history retention mode.
class HistorySettingsPage extends StatefulWidget {
  final LensStore store;
  const HistorySettingsPage({super.key, required this.store});

  @override
  State<HistorySettingsPage> createState() => _HistorySettingsPageState();
}

class _HistorySettingsPageState extends State<HistorySettingsPage> {
  static const _cleanOptions = <(String, String)>[
    (LensStore.historyCleanOff, '不自动清除'),
    (LensStore.historyCleanStartup, '每次启动 APP 时'),
    (LensStore.historyCleanDaily, '每天'),
    (LensStore.historyCleanWeekly, '每周'),
    (LensStore.historyCleanMonthly, '每月'),
  ];

  String get _cleanLabel => _cleanOptions
      .firstWhere(
        (e) => e.$1 == widget.store.historyAutoClean,
        orElse: () => _cleanOptions.first,
      )
      .$2;

  Future<void> _pickAutoClean() async {
    final v = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.all(14),
              child: Text(
                '自动清除发送历史',
                style: TextStyle(fontWeight: FontWeight.w600),
              ),
            ),
            for (final e in _cleanOptions)
              ListTile(
                leading: Icon(
                  widget.store.historyAutoClean == e.$1
                      ? Icons.check_circle
                      : Icons.radio_button_unchecked,
                  color: widget.store.historyAutoClean == e.$1
                      ? Theme.of(ctx).colorScheme.primary
                      : null,
                ),
                title: Text(e.$2),
                onTap: () => Navigator.pop(ctx, e.$1),
              ),
            const SizedBox(height: 6),
          ],
        ),
      ),
    );
    if (v == null || v == widget.store.historyAutoClean) return;
    await widget.store.setHistoryAutoClean(v);
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('发送历史')),
      body: ListView(
        children: [
          const SectionHeader('历史保留方式'),
          for (final entry in const [
            (LensStore.historyUploadOnly, '仅上传', '仅保留发送记录,不在本机存储图片/视频'),
            (LensStore.historyKeepImage, '图片/视频留档', '历史条目附带图片或视频,可查看并保存至系统相册'),
            (LensStore.historyNoTrace, '不留任何痕迹', '不在本机保留任何发送记录'),
          ])
            RadioListTile<String>(
              value: entry.$1,
              // ignore: deprecated_member_use
              groupValue: widget.store.historyMode,
              title: Text(entry.$2),
              subtitle: Text(entry.$3),
              // ignore: deprecated_member_use
              onChanged: (v) async {
                if (v == null) return;
                await widget.store.setHistoryMode(v);
                if (mounted) setState(() {});
              },
            ),
          const SectionHeader('自动清除'),
          ListTile(
            leading: const Icon(Icons.auto_delete_outlined),
            title: const Text('定期自动清除历史'),
            subtitle: const Text('按周期删除全部发送记录与留档图片/视频;不影响配对与连接记忆'),
            trailing: Text(
              _cleanLabel,
              style: TextStyle(color: PLColors.of(context).textSecondary),
            ),
            onTap: _pickAutoClean,
          ),
        ],
      ),
    );
  }
}

/// Connection state chip shared by the settings entry list and the
/// connection page's device tiles.
Widget linkChip(LensLinkState link) {
  return Builder(
    builder: (context) {
      final c = PLColors.of(context);
      final (label, color) = switch (link) {
        LensLinkState.connected => ('已连接', c.success),
        LensLinkState.connecting => ('连接中', c.accent),
        LensLinkState.disconnected => ('未连接', c.textTertiary),
      };
      return Chip(
        label: Text(label, style: TextStyle(color: color, fontSize: 12)),
        visualDensity: VisualDensity.compact,
        side: BorderSide(color: color),
        backgroundColor: color.withValues(alpha: 0.12),
      );
    },
  );
}

/// Quality label helper for the capture entry's summary line.
String qualityLabel(String quality) => switch (quality) {
  LensStore.qualityHigh => '原图',
  LensStore.qualityMedium => '高',
  LensStore.qualityLow => '中',
  LensStore.qualityVeryLow => '低',
  LensStore.qualityUltraLow => '极低',
  _ => quality,
};

/// Preview-stream quality label helper for the capture entry's summary line.
String previewQualityLabel(String quality) => switch (quality) {
  LensStore.previewQualityUltraLow => '推流:极低',
  LensStore.previewQualityLow => '推流:低',
  LensStore.previewQualityMedium => '推流:中',
  LensStore.previewQualityHigh => '推流:高',
  _ => '推流:中',
};

/// History-mode label helper for the history entry's summary line.
String historyModeLabel(String mode) => switch (mode) {
  LensStore.historyUploadOnly => '仅上传',
  LensStore.historyKeepImage => '图片/视频留档',
  LensStore.historyNoTrace => '不留任何痕迹',
  _ => mode,
};

/// Theme-mode label helper for the display entry's summary line.
String themeModeLabel(String mode) => switch (mode) {
  LensStore.themeSystem => '跟随系统',
  LensStore.themeLight => '浅色',
  LensStore.themeDark => '深色',
  _ => '跟随系统',
};

/// 显示 — app-wide theme mode (system / light / dark; R6).
class DisplaySettingsPage extends StatefulWidget {
  final LensStore store;

  /// 玻璃开关这类「读 store 的对话框 UI」需要一个显式重建信号：设置页
  /// pop 回工作页时 IndexedStack 不会重建，只能由 HomeScreen._refresh 兜。
  final VoidCallback onChanged;
  const DisplaySettingsPage({
    super.key,
    required this.store,
    required this.onChanged,
  });

  @override
  State<DisplaySettingsPage> createState() => _DisplaySettingsPageState();
}

class _DisplaySettingsPageState extends State<DisplaySettingsPage> {
  static const _themeModeOptions = <(String, String)>[
    (LensStore.themeSystem, '跟随系统'),
    (LensStore.themeLight, '浅色'),
    (LensStore.themeDark, '深色'),
  ];

  Future<void> _pickThemeMode() async {
    final v = await showModalBottomSheet<String>(
      context: context,
      // No explicit backgroundColor: the sheet follows the ambient theme in
      // BOTH modes (same reason as _pickFontSize above — a hardcoded dark
      // sheet background would stay dark under the light theme).
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.all(14),
              child: Text(
                '主题模式',
                style: TextStyle(fontWeight: FontWeight.w600),
              ),
            ),
            for (final e in _themeModeOptions)
              ListTile(
                leading: Icon(
                  widget.store.themeMode == e.$1
                      ? Icons.check_circle
                      : Icons.radio_button_unchecked,
                  color: widget.store.themeMode == e.$1
                      ? Theme.of(ctx).colorScheme.primary
                      : null,
                ),
                title: Text(e.$2),
                onTap: () => Navigator.pop(ctx, e.$1),
              ),
            const SizedBox(height: 6),
          ],
        ),
      ),
    );
    if (v == null || v == widget.store.themeMode) return;
    // Dual-write (same convention as globalUpdateAvailable): the store holds
    // the value across restarts; the notifier re-themes MaterialApp live —
    // writing the store alone would need an app restart to take effect
    // (HomeScreen._refresh can't reach above LensApp).
    await widget.store.setThemeMode(v);
    globalThemeMode.value = v;
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('显示')),
      body: ListView(
        children: [
          const SectionHeader('主题'),
          ListTile(
            leading: const Icon(Icons.contrast),
            title: const Text('主题模式'),
            subtitle: const Text('应用整体配色;「跟随系统」随手机系统深浅色自动切换'),
            trailing: Text(
              themeModeLabel(widget.store.themeMode),
              style: TextStyle(color: PLColors.of(context).textSecondary),
            ),
            onTap: _pickThemeMode,
          ),
        ],
      ),
    );
  }
}

/// 输入区外观（工作子设置）：毛玻璃开关 + 透明度滑条 + 壁纸入口。
///
/// 滑条拖动时只写 store（内存/SharedPreferences 缓存）并重建本页，
/// `onChangeEnd` 才回调 HomeScreen 刷新工作页——避免拖动过程中整树重建。
class GlassDockSettingsPage extends StatefulWidget {
  final LensStore store;
  final VoidCallback onChanged;
  const GlassDockSettingsPage({
    super.key,
    required this.store,
    required this.onChanged,
  });

  @override
  State<GlassDockSettingsPage> createState() => _GlassDockSettingsPageState();
}

class _GlassDockSettingsPageState extends State<GlassDockSettingsPage> {
  Widget _slider({
    required String title,
    required String hint,
    required double value,
    required double min,
    required double max,
    required String label,
    required Future<void> Function(double) persist,
  }) {
    final c = PLColors.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                title,
                style: const TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                ),
              ),
              Text(
                label,
                style: TextStyle(fontSize: 12, color: c.textSecondary),
              ),
            ],
          ),
          Slider(
            value: value,
            min: min,
            max: max,
            onChanged: (v) async {
              await persist(v);
              if (mounted) setState(() {});
            },
            onChangeEnd: (_) => widget.onChanged(),
          ),
          Text(hint, style: TextStyle(fontSize: 11, color: c.textDisabled)),
          const SizedBox(height: 4),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.store;
    return Scaffold(
      appBar: AppBar(title: const Text('输入区外观')),
      body: ListView(
        children: [
          SwitchListTile(
            secondary: const Icon(Icons.blur_on),
            title: const Text('毛玻璃'),
            // 2026-12-12:作用范围从输入栏扩到对话页的顶栏、跳转/回底按钮
            // (1.4.0 校正:弹出卡片/命令面板已改为不透明卡面,不受透明度滑条影响)。
            subtitle: const Text('作用于对话页的输入栏、顶部栏与跳转/回底按钮；关闭后退回普通卡片'),
            value: s.workGlassDock,
            onChanged: (v) async {
              await s.setWorkGlassDock(v);
              if (mounted) setState(() {});
              widget.onChanged();
            },
          ),
          Divider(color: PLColors.of(context).divider, height: 1),
          _slider(
            title: '透明度',
            hint: '越高越遮，越低越透',
            value: s.workGlassTintAlpha,
            min: 0.02,
            max: 0.60,
            label: '${(s.workGlassTintAlpha * 100).round()}%',
            persist: s.setWorkGlassTintAlpha,
          ),
          Divider(color: PLColors.of(context).divider, height: 1),
          // 壁纸与毛玻璃是同一套外观:背景图放在这页,不再单独占工作设置
          // 一级入口(2026-12-11 用户要求)。
          ListTile(
            leading: const Icon(Icons.wallpaper),
            title: const Text('壁纸'),
            subtitle: ValueListenableBuilder<String?>(
              valueListenable: globalWallpaperPath,
              builder: (context, path, __) => Text(
                path == null || path.isEmpty
                    ? '设置工作会话页背景图，自动裁切'
                    : '已设置 · 点击更换或移除',
              ),
            ),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute(
                builder: (_) => WallpaperSettingsPage(store: widget.store),
              ),
            ),
          ),
          const SizedBox(height: 8),
          const SectionHeader('预览'),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 2, 16, 18),
            child: _preview(context),
          ),
        ],
      ),
    );
  }

  /// 示例内容：一个彩色渐变块（模拟图片）+ 两行文字。上下各放一份，
  /// 上半是原样、下半盖玻璃，方便直接对比「遮挡前 / 遮挡后」。
  Widget _sampleContent(BuildContext context) {
    final c = PLColors.of(context);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          width: 46,
          height: 46,
          decoration: BoxDecoration(
            gradient: const LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [Color(0xFF4EA1D3), Color(0xFF7ED957)],
            ),
            borderRadius: BorderRadius.circular(8),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '这是一段示例对话内容，用来观察玻璃的透光与底色效果。',
                style: TextStyle(
                  fontSize: 12,
                  height: 1.5,
                  color: c.textSecondary,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                '拖动上面的滑条，这块玻璃会实时变化。',
                style: TextStyle(
                  fontSize: 12,
                  height: 1.5,
                  color: c.textTertiary,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  /// 实时预览：上半原样内容，下半同一份内容 + 玻璃覆盖，直接对比遮挡效果。
  Widget _preview(BuildContext context) {
    final c = PLColors.of(context);
    return Container(
      height: 236,
      decoration: BoxDecoration(
        // 预览块直接用工作页背景色当底衬，玻璃覆盖在上面。
        color: c.scaffoldBg,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: c.divider.withValues(alpha: .4)),
      ),
      clipBehavior: Clip.antiAlias,
      child: Stack(
        children: [
          // 上半：原样内容（无玻璃）
          Positioned(
            top: 10,
            left: 12,
            right: 12,
            child: _sampleContent(context),
          ),
          Positioned(
            top: 108,
            left: 12,
            right: 12,
            child: Divider(height: 1, color: c.divider.withValues(alpha: .5)),
          ),
          // 下半：同一份内容 + 与工作页共用的玻璃壳覆盖在上面
          Positioned(
            top: 118,
            left: 10,
            right: 10,
            bottom: 10,
            child: Stack(
              fit: StackFit.expand,
              children: [
                Padding(
                  padding: const EdgeInsets.all(4),
                  child: _sampleContent(context),
                ),
                Positioned.fill(
                  child: workGlassShell(
                    context: context,
                    store: widget.store,
                    child: const SizedBox.expand(),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 工作 设置子页面
class WorkBetaSettingsPage extends StatefulWidget {
  final LensStore store;
  final VoidCallback onChanged;
  const WorkBetaSettingsPage({
    super.key,
    required this.store,
    required this.onChanged,
  });

  @override
  State<WorkBetaSettingsPage> createState() => _WorkBetaSettingsPageState();
}

class _WorkBetaSettingsPageState extends State<WorkBetaSettingsPage> {
  static const _fontSizeOptions = [
    (0.85, '较小'),
    (1.0, '标准(默认)'),
    (1.15, '较大'),
    (1.3, '超大'),
  ];

  /// 定位条三项设置的一行摘要(入口副标题)——不点进去也能看出当前状态,
  /// 省得为"关没关"再进一层。
  String _railSummary() {
    if (!widget.store.workRailEnabled) return '已关闭';
    final side = widget.store.workRailSide == LensStore.workRailSideLeft
        ? '左侧'
        : '右侧';
    final compact = widget.store.workRailSkipCompacted
        ? '压缩前不进轮次列表'
        : '全部历史进轮次列表';
    return '$side · $compact';
  }

  String _newSessionSummary() {
    if (widget.store.workNewSessionMode != LensStore.workNewSessionDirect) {
      return '每次选择模式';
    }
    return '直接开始 · ${workPresetName(widget.store.workDefaultPreset)}';
  }

  Future<void> _openNewSessionSettings() async {
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => NewSessionSettingsPage(
          store: widget.store,
          onChanged: widget.onChanged,
        ),
      ),
    );
    if (mounted) setState(() {});
  }

  String _fontSizeLabel(double scale) {
    for (final opt in _fontSizeOptions) {
      if ((opt.$1 - scale).abs() < 0.05) return opt.$2;
    }
    return '标准(默认)';
  }

  Future<void> _pickFontSize() async {
    final v = await showModalBottomSheet<double>(
      context: context,
      // No explicit backgroundColor (R6): the sheet must follow the ambient
      // theme in BOTH modes — the old hardcoded dark 0xFF1E2228 kept the sheet
      // dark and unreadable under the light theme.
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.all(16),
              child: Text(
                '工作页文字大小',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
              ),
            ),
            for (final opt in _fontSizeOptions)
              ListTile(
                title: Text(opt.$2),
                trailing: (opt.$1 - widget.store.workFontSizeScale).abs() < 0.05
                    ? Icon(
                        Icons.check,
                        color: Theme.of(ctx).colorScheme.primary,
                      )
                    : null,
                onTap: () => Navigator.pop(ctx, opt.$1),
              ),
          ],
        ),
      ),
    );
    if (v == null || (v - widget.store.workFontSizeScale).abs() < 0.01) return;
    await widget.store.setWorkFontSizeScale(v);
    if (mounted) setState(() {});
    widget.onChanged();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('工作')),
      body: ListView(
        children: [
          SwitchListTile(
            secondary: const Icon(Icons.power_settings_new),
            title: const Text('启用工作'),
            subtitle: const Text('在手机上镜像并操作电脑会话;开启后出现"工作"标签页'),
            value: widget.store.workBetaEnabled,
            // 1.2.0 起默认开启,且不再弹「3 秒确认」——直接拨动即生效。
            onChanged: (v) async {
              await widget.store.setWorkBetaEnabled(v);
              WorkStore.instance.onBetaSwitchChanged(widget.store);
              if (mounted) setState(() {});
              widget.onChanged();
            },
          ),
          Divider(color: PLColors.of(context).divider, height: 1),
          ListTile(
            leading: const Icon(Icons.format_size),
            title: const Text('工作页文字大小'),
            subtitle: const Text('更改工作页及工作对话文字大小，其他标签页不受此控制。'),
            trailing: Text(
              _fontSizeLabel(widget.store.workFontSizeScale),
              style: TextStyle(color: PLColors.of(context).textSecondary),
            ),
            onTap: _pickFontSize,
          ),
          ListTile(
            leading: const Icon(Icons.blur_on),
            title: const Text('输入区外观'),
            subtitle: const Text('毛玻璃开关、透明度与壁纸'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute(
                builder: (_) => GlassDockSettingsPage(
                  store: widget.store,
                  onChanged: widget.onChanged,
                ),
              ),
            ),
          ),
          ListTile(
            leading: const Icon(Icons.add_circle_outline),
            title: const Text('新建会话'),
            subtitle: Text(_newSessionSummary()),
            trailing: const Icon(Icons.chevron_right),
            onTap: _openNewSessionSettings,
          ),
          ListTile(
            leading: const Icon(Icons.border_left),
            title: const Text('定位条设置'),
            subtitle: Text(_railSummary()),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute(
                builder: (_) => RailSettingsPage(
                  store: widget.store,
                  onChanged: widget.onChanged,
                ),
              ),
            ),
          ),
          // 提醒与后台收进工作子设置(2026-12 用户要求):后台保活与
          // 会话完成提醒都只服务于工作页,不该占主设置一级入口。
          ListTile(
            leading: const Icon(Icons.notifications_active_outlined),
            title: const Text('提醒与后台'),
            subtitle: Text(reminderSummary(widget.store)),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute(
                builder: (_) => ReminderBackgroundSettingsPage(
                  store: widget.store,
                  onChanged: widget.onChanged,
                ),
              ),
            ),
          ),
          // 存储管理已提升为主设置一级入口(2026-11-30 用户要求),
          // 这里不再保留入口,避免两处重复。
        ],
      ),
    );
  }
}

/// 新建会话设置：点击工作区加号时直接使用默认模式，或先手动选择。
class NewSessionSettingsPage extends StatefulWidget {
  final LensStore store;
  final VoidCallback onChanged;
  const NewSessionSettingsPage({
    super.key,
    required this.store,
    required this.onChanged,
  });

  @override
  State<NewSessionSettingsPage> createState() => _NewSessionSettingsPageState();
}

class _NewSessionSettingsPageState extends State<NewSessionSettingsPage> {
  bool get _direct =>
      widget.store.workNewSessionMode == LensStore.workNewSessionDirect;

  Future<void> _setStartMode(String value) async {
    if (value == widget.store.workNewSessionMode) return;
    await widget.store.setWorkNewSessionMode(value);
    if (mounted) setState(() {});
    widget.onChanged();
  }

  Future<void> _pickDefaultPreset() async {
    final preset = await showNewSessionModeSheet(
      context,
      initialPreset: widget.store.workDefaultPreset,
    );
    if (preset == null ||
        preset == widget.store.workDefaultPreset ||
        !mounted) {
      return;
    }
    await widget.store.setWorkDefaultPreset(preset);
    if (mounted) setState(() {});
    widget.onChanged();
  }

  @override
  Widget build(BuildContext context) {
    final current = widget.store.workNewSessionMode;
    return Scaffold(
      appBar: AppBar(title: const Text('新建会话')),
      body: ListView(
        children: [
          const SectionHeader('点击加号后'),
          RadioListTile<String>(
            value: LensStore.workNewSessionDirect,
            // ignore: deprecated_member_use
            groupValue: current,
            title: const Text('使用默认模式'),
            subtitle: const Text('不弹模式选择，直接创建并进入会话'),
            // ignore: deprecated_member_use
            onChanged: (v) {
              if (v != null) _setStartMode(v);
            },
          ),
          RadioListTile<String>(
            value: LensStore.workNewSessionAsk,
            // ignore: deprecated_member_use
            groupValue: current,
            title: const Text('每次选择模式'),
            subtitle: const Text('先选择标准、PTC、极简或创造模式，再进入会话'),
            // ignore: deprecated_member_use
            onChanged: (v) {
              if (v != null) _setStartMode(v);
            },
          ),
          const Divider(),
          ListTile(
            leading: const Icon(Icons.smart_toy_outlined),
            title: const Text('默认模式'),
            subtitle: Text(
              _direct
                  ? workPresetById(widget.store.workDefaultPreset)
                            ?.description ??
                        '点击工作区加号时使用此模式'
                  : '先切换为「使用默认模式」后再调整',
            ),
            trailing: Text(
              workPresetName(widget.store.workDefaultPreset) ?? '标准模式',
              style: TextStyle(color: PLColors.of(context).textSecondary),
            ),
            enabled: _direct,
            onTap: _direct ? _pickDefaultPreset : null,
          ),
        ],
      ),
    );
  }
}

/// 定位条设置子页面:位置 / 总开关 / 压缩段裁剪。
///
/// 三项只围绕"定位条"这一件事联动,收拢成独立子页——工作页设置列表里
/// 只留一个带摘要的入口,不再平铺三条同主题项。
class RailSettingsPage extends StatefulWidget {
  final LensStore store;
  final VoidCallback onChanged;
  const RailSettingsPage({
    super.key,
    required this.store,
    required this.onChanged,
  });

  @override
  State<RailSettingsPage> createState() => _RailSettingsPageState();
}

class _RailSettingsPageState extends State<RailSettingsPage> {
  /// 贴边侧(默认右;左侧为不习惯右侧用户的兼容选项)。值走
  /// LensStore.workRailSide 白名单(非法值在 store 侧已退化为 right)。
  static const _railSideOptions = <(String, String)>[
    (LensStore.workRailSideRight, '右侧(默认)'),
    (LensStore.workRailSideLeft, '左侧'),
  ];

  String _railSideLabel(String side) {
    for (final opt in _railSideOptions) {
      if (opt.$1 == side) return opt.$2;
    }
    return '右侧(默认)';
  }

  Future<void> _pickRailSide() async {
    final v = await showModalBottomSheet<String>(
      context: context,
      // 不设 backgroundColor:跟随环境主题(浅色模式下的可读性,同 _pickFontSize)
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.all(16),
              child: Text(
                '定位条位置',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
              ),
            ),
            for (final opt in _railSideOptions)
              ListTile(
                title: Text(opt.$2),
                trailing: widget.store.workRailSide == opt.$1
                    ? Icon(
                        Icons.check,
                        color: Theme.of(ctx).colorScheme.primary,
                      )
                    : null,
                onTap: () => Navigator.pop(ctx, opt.$1),
              ),
          ],
        ),
      ),
    );
    if (v == null || v == widget.store.workRailSide) return;
    await widget.store.setWorkRailSide(v);
    if (mounted) setState(() {});
    // 必须回调:HomeScreen._refresh → WorkScreen 重建,_ChatViewState.build
    // 重读 store.workRailSide,侧别当帧生效(State 复用,视口不跳)。
    widget.onChanged();
  }

  Future<void> _setRailEnabled(bool v) async {
    await widget.store.setWorkRailEnabled(v);
    if (mounted) setState(() {});
    // 同 _pickRailSide：回调让 HomeScreen._refresh 重建 WorkScreen，
    // _ChatViewState.build 重读 store.workRailEnabled，开关当帧生效。
    widget.onChanged();
  }

  Future<void> _setRailSkipCompacted(bool v) async {
    await widget.store.setWorkRailSkipCompacted(v);
    if (mounted) setState(() {});
    widget.onChanged();
  }

  @override
  Widget build(BuildContext context) {
    // 总开关关掉时,位置与压缩裁剪都没有意义 → 整组置灰(而非隐藏),
    // 让用户看得见"还有这些选项,只是被总开关管着"。
    final enabled = widget.store.workRailEnabled;
    return Scaffold(
      appBar: AppBar(title: const Text('定位条设置')),
      body: ListView(
        children: [
          const SectionHeader('显示'),
          SwitchListTile(
            secondary: const Icon(Icons.swap_vert),
            title: const Text('显示定位条'),
            subtitle: const Text('关闭后对话页不再出现轮次定位按钮,上下滑动也不会浮出上一轮/下一轮/轮次列表'),
            value: enabled,
            onChanged: _setRailEnabled,
          ),
          ListTile(
            enabled: enabled,
            leading: const Icon(Icons.border_left),
            title: const Text('定位条位置'),
            subtitle: const Text('三个定位按钮贴屏幕哪一侧(默认右侧);习惯单手哪边就选哪边'),
            trailing: Text(
              _railSideLabel(widget.store.workRailSide),
              style: TextStyle(color: PLColors.of(context).textSecondary),
            ),
            onTap: enabled ? _pickRailSide : null,
          ),
          const SectionHeader('压缩'),
          SwitchListTile(
            secondary: const Icon(Icons.compress),
            title: const Text('压缩前历史不进定位条'),
            subtitle: Text(
              enabled
                  ? '会话被 /compact 压缩后,压缩之前的回合不再出现在轮次列表与上一轮/下一轮中'
                  : '需先开启「显示定位条」',
            ),
            value: widget.store.workRailSkipCompacted,
            // 总开关关闭时本条不可用(子设置没有意义)
            onChanged: enabled ? _setRailSkipCompacted : null,
          ),
        ],
      ),
    );
  }
}

/// 提醒与后台(A6)：后台活动总开关 + 电池/自启动引导 + 会话完成提醒与铃声。
///
/// 设计取舍：
/// - 后台活动关闭时，离开 App 会断开所有连接（工作 socket / 取景 socket），
///   对应契约 #4 的 shouldDropLinksOnPause；
/// - 后台活动开启后，前台服务只负责保活，取景页仍在退后台时释放相机（不
///   在后台偷偷取景）；
/// - 消息提醒默认只在后台发；「前台也提醒」默认关，打开后仅当用户没停留在
///   该会话时才弹（避免正在看的会话重复提醒）。
class ReminderBackgroundSettingsPage extends StatefulWidget {
  final LensStore store;
  final VoidCallback onChanged;
  const ReminderBackgroundSettingsPage({
    super.key,
    required this.store,
    required this.onChanged,
  });

  @override
  State<ReminderBackgroundSettingsPage> createState() =>
      _ReminderBackgroundSettingsPageState();
}

class _ReminderBackgroundSettingsPageState
    extends State<ReminderBackgroundSettingsPage>
    with WidgetsBindingObserver {
  /// 原生查询结果：null = 尚未查到（显示"查询中"式文案，不阻塞操作）。
  bool? _ignoringBattery;
  bool? _notificationsEnabled;

  /// 铃声副标题：先用本地退化文案，原生返回系统铃声名后替换。
  String _ringtoneTitle = '系统默认';

  /// 原生状态查询去抖：连续触发（initState + 开关回调 + resumed）只跑一次，
  /// 且并发时复用同一个 Future——原来的实现是三发原生查询串行 await，
  /// 每次开关回调都排在后面，开关一拨就要等整串跑完。
  Future<void>? _refreshInFlight;

  /// 查询完成后只提交一次 setState（三个字段一起写，避免三次整页 rebuild）。
  Timer? _refreshDebounce;

  /// 乐观值：开关回调先把新值记在这里并立刻 rebuild，落盘完成后再清掉
  /// 交回 store。SharedPreferences 的 setBool 是异步的（apply 走磁盘 IO），
  /// 直接读 store 会拿到旧值——那正是"点了开关视觉上没动"的另一半原因。
  bool? _optimisticBackground;
  bool? _optimisticNotify;
  bool? _optimisticSilent;

  bool get _background =>
      _optimisticBackground ?? widget.store.backgroundActivityEnabled;
  bool get _notify => _optimisticNotify ?? widget.store.notifySessionDone;
  bool get _silent =>
      _optimisticSilent ?? widget.store.notifySilentInForeground;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _ringtoneTitle = NotificationBridge.fallbackRingtoneTitle(
      widget.store.notifySoundUri,
    );
    _scheduleRefresh();
  }

  @override
  void dispose() {
    _refreshDebounce?.cancel();
    _refreshDebounce = null;
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 用户从系统设置（电池优化/通知权限/自启动）返回：重新查询真实状态。
    if (state == AppLifecycleState.resumed) _scheduleRefresh();
  }

  /// 去抖后触发原生查询：resumed 与开关回调可能紧挨着到达（跳系统设置再
  /// 回来、手指连拨开关），合并成一次查询，避免每次都付三次 MethodChannel
  /// 往返的代价。
  void _scheduleRefresh() {
    _refreshDebounce?.cancel();
    _refreshDebounce = Timer(const Duration(milliseconds: 120), () {
      _refreshDebounce = null;
      unawaited(_refreshNativeState());
    });
  }

  Future<void> _refreshNativeState() {
    final inFlight = _refreshInFlight;
    if (inFlight != null) return inFlight;
    final future = _refreshNativeStateOnce();
    _refreshInFlight = future;
    return future;
  }

  /// 铃声标题的权威来源是用户刚在系统选择器里选中的那一个：picker 返回的
  /// title 已经由原生按新 Uri 解析过。之后的去抖刷新若再查一次原生并覆盖，
  /// 会出现"标题闪回旧值"（甚至在原生查询慢于落盘时永久停在旧标题）。
  /// 记下这个 Uri，刷新时同 Uri 一律不覆盖。
  String? _pickedTitleUri;

  Future<void> _refreshNativeStateOnce() async {
    // 查询开始时记下铃声 Uri：返回时若用户已经换了铃声，这份结果就是过期的。
    final uriAtStart = widget.store.notifySoundUri;
    try {
      // 三个查询彼此独立，并行发出（原来是串行 await，一次查询的耗时会
      // 累加三次）。
      final results = await Future.wait([
        BackgroundService.instance.isIgnoringBatteryOptimizations(),
        NotificationBridge.instance.areNotificationsEnabled(),
        NotificationBridge.instance.ringtoneTitle(uriAtStart),
      ]);
      if (!mounted) return;
      setState(() {
        _ignoringBattery = results[0] as bool;
        _notificationsEnabled = results[1] as bool;
        // picker 选中的标题优先；Uri 已变（换了铃声）时这份结果作废。
        if (widget.store.notifySoundUri == uriAtStart &&
            uriAtStart != _pickedTitleUri) {
          _ringtoneTitle = results[2] as String;
        }
      });
    } finally {
      _refreshInFlight = null;
    }
  }

  /// 拨动「后台活动」：只做「乐观 rebuild + 落盘」两件事，其余全部甩到后台。
  ///
  /// 卡顿根因（2026-12-06 用户反馈"卡两秒"）：旧实现在这个回调里串行
  /// await 了 ①SharedPreferences 写入 ②申请通知权限 ③BackgroundService.sync
  /// （内含 isRunning + start 两次 MethodChannel）④_refreshNativeState（三次
  /// MethodChannel），而且在整串跑完之前一次 setState 都没有——开关的视觉
  /// 状态要等这一整串原生往返全部结束才翻转，用户看到的就是"点了没反应，
  /// 然后突然一起动"。现在：先记乐观值并立刻 rebuild（开关这一帧就动），
  /// 写盘与原生调用全部 unawaited 化，原生状态查询走上面的去抖。
  void _setBackgroundActivity(bool v) {
    if (mounted) setState(() => _optimisticBackground = v);
    widget.onChanged();
    unawaited(
      _persist(
        () => widget.store.setBackgroundActivityEnabled(v),
        () => widget.store.backgroundActivityEnabled,
        () => _optimisticBackground = null,
        v,
      ),
    );
    if (v && _notify) {
      // Android 13+ 通知需要运行时权限：用户刚表达"我要后台提醒"，此刻
      // 申请最自然；低版本/已授予直接返回 true。系统弹窗本来就异步，
      // 不 await。
      unawaited(NotificationBridge.instance.requestNotificationPermission());
    }
    // 前台服务同步挪出回调（main._refresh 也会再同步一次，幂等）。
    unawaited(BackgroundService.instance.sync(widget.store));
    // 原生状态（电池优化/通知权限/铃声名）去抖后再查，不占住开关这一帧。
    _scheduleRefresh();
  }

  void _setNotifySessionDone(bool v) {
    if (mounted) setState(() => _optimisticNotify = v);
    widget.onChanged();
    unawaited(
      _persist(
        () => widget.store.setNotifySessionDone(v),
        () => widget.store.notifySessionDone,
        () => _optimisticNotify = null,
        v,
      ),
    );
    if (v) {
      unawaited(NotificationBridge.instance.requestNotificationPermission());
    }
    _scheduleRefresh();
  }

  void _setNotifySilentInForeground(bool v) {
    if (mounted) setState(() => _optimisticSilent = v);
    widget.onChanged();
    unawaited(
      _persist(
        () => widget.store.setNotifySilentInForeground(v),
        () => widget.store.notifySilentInForeground,
        () => _optimisticSilent = null,
        v,
      ),
    );
  }

  /// 落盘后交回 store 的权威值：乐观字段清掉，若与预期不同再补一次 rebuild。
  /// 用户连拨开关时，清掉的是"最后一次拨动"的那个值——用捕获的 v 比对，
  /// 中途被新拨动覆盖的情况不会把旧值当权威刷回去。
  Future<void> _persist(
    Future<void> Function() write,
    bool Function() read,
    void Function() clearOptimistic,
    bool expected,
  ) async {
    try {
      await write();
    } catch (_) {
      // 写盘失败（磁盘满 / 平台异常）：乐观值直接作废，UI 退回真实值。
    }
    if (!mounted) {
      clearOptimistic();
      return;
    }
    if (read() == expected) {
      clearOptimistic();
      return;
    }
    setState(clearOptimistic);
  }

  Future<void> _pickRingtone() async {
    final pick = await NotificationBridge.instance.pickRingtone(
      widget.store.notifySoundUri,
    );
    if (pick == null) return; // 用户取消
    // uri == '' 是"静音"，必须原样落盘（null 才表示系统默认）。
    await widget.store.setNotifySoundUri(pick.uri);
    _pickedTitleUri = pick.uri;
    if (mounted) setState(() => _ringtoneTitle = pick.title);
    widget.onChanged();
  }

  Future<void> _previewRingtone() async {
    await NotificationBridge.instance.previewRingtone(
      widget.store.notifySoundUri,
    );
  }

  Future<void> _requestIgnoreBattery() async {
    final ok = await BackgroundService.instance
        .requestIgnoreBatteryOptimizations();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(ok ? '已打开电池优化设置' : '无法打开电池优化设置,请在系统设置中手动允许')),
    );
    await _refreshNativeState();
  }

  Future<void> _openAutoStart() async {
    await BackgroundService.instance.openAutoStartSettings();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('请在系统设置中允许 PhoneLens 自启动/后台运行')),
    );
  }

  Future<void> _sendTest() async {
    await NotificationBridge.instance.showSessionDone(
      sessionId: '',
      title: '会话已完成',
      body: '测试提醒 · 工作区 · 示例会话',
      soundUri: widget.store.notifySoundUri,
    );
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('已发送测试提醒')));
  }

  @override
  Widget build(BuildContext context) {
    final colors = PLColors.of(context);
    final background = _background;
    final notify = _notify;
    final silent = _silent;
    final batteryText = _ignoringBattery == null
        ? '查询中…'
        : (_ignoringBattery! ? '已允许' : '未允许，后台可能被系统限制');
    final permissionText = _notificationsEnabled == null
        ? '查询中…'
        : (_notificationsEnabled! ? '已开启' : '未开启，通知不会显示');
    return Scaffold(
      appBar: AppBar(title: const Text('提醒与后台')),
      body: ListView(
        children: [
          const SectionHeader('后台活动'),
          SwitchListTile(
            secondary: const Icon(Icons.play_circle_outline),
            title: const Text('后台活动'),
            subtitle: const Text('关闭：离开 App 即断开连接；开启：后台保持连接'),
            value: background,
            onChanged: _setBackgroundActivity,
          ),
          ListTile(
            enabled: background,
            leading: const Icon(Icons.battery_saver_outlined),
            title: const Text('电池优化'),
            subtitle: Text(batteryText),
            trailing: Icon(
              _ignoringBattery == true
                  ? Icons.check_circle
                  : Icons.chevron_right,
              color: _ignoringBattery == true ? colors.success : null,
            ),
            onTap: background ? _requestIgnoreBattery : null,
          ),
          ListTile(
            enabled: background,
            leading: const Icon(Icons.rocket_launch_outlined),
            title: const Text('厂商自启动'),
            subtitle: const Text('允许 PhoneLens 后台常驻'),
            trailing: const Icon(Icons.chevron_right),
            onTap: background ? _openAutoStart : null,
          ),
          ListTile(
            leading: const Icon(Icons.notifications_active_outlined),
            title: const Text('通知权限'),
            subtitle: Text(permissionText),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => NotificationBridge.instance.openNotificationSettings(),
          ),
          const SectionHeader('消息提醒'),
          SwitchListTile(
            secondary: const Icon(Icons.notifications_outlined),
            title: const Text('消息提醒'),
            subtitle: Text(
              notify
                  ? (background ? '会话完成时通知，只显示工作区与会话名' : '后台提醒需开启后台活动')
                  : '不发送提醒',
            ),
            value: notify,
            onChanged: _setNotifySessionDone,
          ),
          ListTile(
            enabled: notify,
            leading: const Icon(Icons.music_note_outlined),
            title: const Text('提醒铃声'),
            subtitle: Text(_ringtoneTitle),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                IconButton(
                  tooltip: '试听',
                  icon: const Icon(Icons.play_arrow),
                  onPressed: notify ? _previewRingtone : null,
                ),
                const Icon(Icons.chevron_right),
              ],
            ),
            onTap: notify ? _pickRingtone : null,
          ),
          SwitchListTile(
            secondary: const Icon(Icons.phone_iphone),
            title: const Text('前台时不提醒'),
            subtitle: Text(silent ? '仅在后台提醒' : '前台也提醒'),
            value: silent,
            onChanged: notify ? _setNotifySilentInForeground : null,
          ),
          ListTile(
            leading: const Icon(Icons.send_outlined),
            title: const Text('发送测试提醒'),
            subtitle: const Text('发一条示例通知，检查权限与铃声'),
            onTap: _sendTest,
          ),
        ],
      ),
    );
  }
}
