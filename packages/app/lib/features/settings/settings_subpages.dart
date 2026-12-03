import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../../core/api.dart';
import '../../core/camera_socket.dart';
import '../../core/global_link.dart';
import '../pair/pair_screen.dart';
import '../work/work_presets.dart';
import '../work/work_screen.dart' show showNewSessionModeSheet;
import '../work/work_store.dart';
import '../../ui/theme_tokens.dart';
import 'settings_screen.dart' show SectionHeader;

/// The settings screen collapsed into a few entry points; each page here
/// keeps the original tiles and behaviour verbatim, just regrouped.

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
      setState(() => _hostVersion = info['version'] as String?);
    } catch (_) {
      if (mounted) setState(() => _hostVersion = null);
    } finally {
      _probingVersion = false;
    }
    try {
      final pi = await PackageInfo.fromPlatform();
      if (mounted) setState(() => _appVersion = pi.version);
    } catch (_) {}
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
                    leading: Icon(
                      activeId == s.id
                          ? Icons.computer
                          : Icons.computer_outlined,
                      color: activeId == s.id
                          ? PLColors.of(context).success
                          : null,
                    ),
                    title: Text(s.name),
                    subtitle: Text('${s.host}:${s.port}'),
                    trailing: activeId == s.id ? linkChip(link) : null,
                    onTap: () => _serverActions(s),
                  ),
                if (activeId != null)
                  Builder(
                    builder: (ctx) {
                      final mismatch =
                          _hostVersion != null &&
                          _appVersion != null &&
                          _hostVersion != _appVersion;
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
                          _hostVersion ?? '—',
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
            subtitle: const Text('当前电脑不可达(如切换网络)时,自动扫描并切换到可用的已配对电脑;默认关闭'),
            value: widget.store.autoSelect,
            onChanged: (v) async {
              await widget.store.setAutoSelect(v);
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

  /// 上传画质选项：(存储值, 档位名, 说明)。说明保持一行、只讲关键差异。
  static const _uploadQualityOptions = <(String, String, String)>[
    (LensStore.qualityHigh, '原图', '原始尺寸'),
    (LensStore.qualityMedium, '高', '2048px,细节最全;传输慢、费用高'),
    (LensStore.qualityLow, '中(默认)', '1280px,覆盖多数需求'),
    (LensStore.qualityVeryLow, '低', '960px,省流量'),
    (LensStore.qualityUltraLow, '极低', '320px,细节不可辨'),
  ];

  /// 推流画质选项：(存储值, 档位名, 说明)。
  static const _previewQualityOptions = <(String, String, String)>[
    (LensStore.previewQualityUltraLow, '极低', '320P 8fps'),
    (LensStore.previewQualityLow, '低', '480P 10fps'),
    (LensStore.previewQualityMedium, '中(默认)', '640P 10fps'),
    (LensStore.previewQualityHigh, '高', '720P 10fps'),
  ];

  (String, String, String) get _uploadQualityEntry =>
      _uploadQualityOptions.firstWhere(
        (e) => e.$1 == widget.store.uploadQuality,
        orElse: () => _uploadQualityOptions[2],
      );

  (String, String, String) get _previewQualityEntry =>
      _previewQualityOptions.firstWhere(
        (e) => e.$1 == widget.store.previewQuality,
        orElse: () => _previewQualityOptions[2],
      );

  String get _uploadQualityLabel => _uploadQualityEntry.$2;
  String get _uploadQualityHint => _uploadQualityEntry.$3;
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
      options: _uploadQualityOptions,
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
            (LensStore.historyUploadOnly, '仅上传', '仅保留发送记录,不在本机存储图片'),
            (LensStore.historyKeepImage, '图片留档', '历史条目附带图片,可查看并保存至系统相册'),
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
            subtitle: const Text('按周期删除全部发送记录与留档图片;不影响配对与连接记忆'),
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
  LensStore.historyKeepImage => '图片留档',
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
  const DisplaySettingsPage({super.key, required this.store});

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
    final side = widget.store.workRailSide == LensStore.workRailSideRight
        ? '右侧'
        : '左侧';
    final compact = widget.store.workRailSkipCompacted ? '压缩前不占刻度' : '全部历史占刻度';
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
  /// 贴边侧(默认左;右侧为不习惯左侧用户的兼容选项)。值走
  /// LensStore.workRailSide 白名单(非法值在 store 侧已退化为 left)。
  static const _railSideOptions = <(String, String)>[
    (LensStore.workRailSideLeft, '左侧(默认)'),
    (LensStore.workRailSideRight, '右侧'),
  ];

  String _railSideLabel(String side) {
    for (final opt in _railSideOptions) {
      if (opt.$1 == side) return opt.$2;
    }
    return '左侧(默认)';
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
            subtitle: const Text('关闭后对话页不再出现贴边快速定位条,纵向拖动全部交还列表滚动'),
            value: enabled,
            onChanged: _setRailEnabled,
          ),
          ListTile(
            enabled: enabled,
            leading: const Icon(Icons.border_left),
            title: const Text('定位条位置'),
            subtitle: const Text('对话页快速定位条贴哪一侧;习惯左侧滑动时选左,否则可选右'),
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
                  ? '会话被 /compact 压缩后,压缩之前的回合不再生成刻度,避免定位条随反复压缩无限增长'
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
