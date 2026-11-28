import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

import '../../core/api.dart';
import '../../core/upload_queue.dart';
import '../../ui/theme_tokens.dart';
import '../work/work_store.dart';
import 'settings_screen.dart' show SectionHeader;

/// 人类可读的字节数(存储管理页与测试共用)。
String formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  if (bytes < 1024 * 1024 * 1024) return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
}

/// 递归统计一个目录的总字节数与文件数;目录不存在/不可读返回 (0, 0)。
Future<(int bytes, int files)> measureDir(Directory dir) async {
  var bytes = 0;
  var files = 0;
  if (!dir.existsSync()) return (0, 0);
  try {
    await for (final e in dir.list(recursive: true, followLinks: false)) {
      if (e is! File) continue;
      try {
        bytes += await e.length();
        files++;
      } catch (_) {
        // 单个文件被占用/删除:跳过,不中断整轮统计
      }
    }
  } catch (_) {
    // 目录不可读:按已统计到的部分返回
  }
  return (bytes, files);
}

/// 上传队列的「真正待传」统计:跳过 `queue.json`(及其 .tmp/.corrupt 备份)
/// ——它们是常驻元数据,队列清空后也会留一个 `[]`(约 2 字节)。
/// 直接数目录文件会让空队列永远显示「1 个待传文件」且清理按钮永远可点
/// (2026-11-28 用户实测反馈)。
Future<(int bytes, int files)> measureQueueDir(Directory dir) async {
  var bytes = 0;
  var files = 0;
  if (!dir.existsSync()) return (0, 0);
  try {
    await for (final e in dir.list(recursive: true, followLinks: false)) {
      if (e is! File) continue;
      final name = e.uri.pathSegments.lastWhere((s) => s.isNotEmpty);
      if (name.startsWith('queue.json')) continue;
      try {
        bytes += await e.length();
        files++;
      } catch (_) {}
    }
  } catch (_) {}
  return (bytes, files);
}

/// 一次扫描的结果。生产由 [_StorageSettingsPageState._scanDirectories] 统计,
/// 测试可经 [StorageSettingsPage.scanOverride] 注入。
class StorageStats {
  final int cacheBytes;
  final int cacheComputers;
  final int downloadBytes;
  final int downloadFiles;
  final int historyBytes;
  final int historyImages;
  final int queueBytes;
  final int queueFiles;
  final int queueItems;
  /// app_flutter 下除上传队列/工作下载/发送历史之外的文件(实测大头是
  /// flutter_assets 这份历史资源副本;release 从安装包读资源,不需要它)。
  final int otherBytes;
  final int otherFiles;

  const StorageStats({
    this.cacheBytes = 0,
    this.cacheComputers = 0,
    this.downloadBytes = 0,
    this.downloadFiles = 0,
    this.historyBytes = 0,
    this.historyImages = 0,
    this.queueBytes = 0,
    this.queueFiles = 0,
    this.queueItems = 0,
    this.otherBytes = 0,
    this.otherFiles = 0,
  });

  int get total => cacheBytes + downloadBytes + historyBytes + queueBytes + otherBytes;
}

/// 存储管理(设置 → 工作 (Beta) → 存储管理):分类列出 PhoneLens 写在
/// 「用户数据」里的目录并支持清理。
///
/// 工作缓存按电脑分目录(每台一份、旧 IP/旧电脑的目录不回收),工作下载
/// 没有其他清理入口,app_flutter 下还有历史调试遗留的 flutter_assets——
/// 系统设置只给一个总数,没有这一页就无从判断(2026-11-28 用户反馈)。
class StorageSettingsPage extends StatefulWidget {
  final LensStore store;
  final VoidCallback onChanged;

  /// 测试注入:替代真实目录扫描(测试环境 FakeAsync 不驱动文件系统 Future)。
  final Future<StorageStats> Function()? scanOverride;
  /// 测试注入:替代「清理工作下载」的真实删目录动作。
  final Future<void> Function()? clearDownloadsOverride;

  /// 测试注入:测试环境没有 path_provider 平台通道。
  final Future<Directory> Function()? supportDirOverride;
  final Future<Directory> Function()? docsDirOverride;

  const StorageSettingsPage({
    super.key,
    required this.store,
    required this.onChanged,
    this.scanOverride,
    this.clearDownloadsOverride,
    this.supportDirOverride,
    this.docsDirOverride,
  });

  @override
  State<StorageSettingsPage> createState() => _StorageSettingsPageState();
}

class _StorageSettingsPageState extends State<StorageSettingsPage> {
  bool _scanning = true;
  StorageStats _stats = const StorageStats();

  Future<Directory> _supportDir() async =>
      widget.supportDirOverride?.call() ?? getApplicationSupportDirectory();

  Future<Directory> _docsDir() async =>
      widget.docsDirOverride?.call() ?? getApplicationDocumentsDirectory();

  @override
  void initState() {
    super.initState();
    unawaited(_scan());
  }

  Future<void> _scan() async {
    if (mounted) setState(() => _scanning = true);
    final override = widget.scanOverride;
    final stats = override != null ? await override() : await _scanDirectories();
    if (!mounted) return;
    setState(() {
      _stats = stats;
      _scanning = false;
    });
  }

  Future<StorageStats> _scanDirectories() async {
    var cacheBytes = 0;
    var cacheComputers = 0;
    var downloadBytes = 0;
    var downloadFiles = 0;
    var historyBytes = 0;
    var historyImages = 0;
    var queueBytes = 0;
    var queueFiles = 0;
    var otherBytes = 0;
    var otherFiles = 0;
    try {
      final support = await _supportDir();
      final root = Directory('${support.path}/work_cache');
      if (root.existsSync()) {
        await for (final e in root.list(followLinks: false)) {
          if (e is! Directory) continue;
          cacheComputers++;
          cacheBytes += (await measureDir(e)).$1;
        }
      }
    } catch (_) {}
    try {
      final docs = await _docsDir();
      (downloadBytes, downloadFiles) = await measureDir(Directory('${docs.path}/work_downloads'));
      (historyBytes, historyImages) = await measureDir(Directory('${docs.path}/history'));
      (queueBytes, queueFiles) = await measureQueueDir(Directory('${docs.path}/upload_queue'));
      // app_flutter 下不受业务四类管辖的东西:实测最大的是 flutter_assets
      // 历史资源副本(128MB),release 运行期并不使用。
      for (final e in docs.listSync(followLinks: false)) {
        final name = e.uri.pathSegments.lastWhere((s) => s.isNotEmpty);
        if (name == 'upload_queue' || name == 'work_downloads' || name == 'history') continue;
        try {
          final m = e is Directory
              ? await measureDir(e)
              : (e is File ? (e.lengthSync(), 1) : (0, 0));
          otherBytes += m.$1;
          otherFiles += m.$2;
        } catch (_) {}
      }
    } catch (_) {}
    return StorageStats(
      cacheBytes: cacheBytes,
      cacheComputers: cacheComputers,
      downloadBytes: downloadBytes,
      downloadFiles: downloadFiles,
      historyBytes: historyBytes,
      historyImages: historyImages,
      queueBytes: queueBytes,
      queueFiles: queueFiles,
      queueItems: UploadQueue.instance.items.value.length,
      otherBytes: otherBytes,
      otherFiles: otherFiles,
    );
  }

  Future<void> _confirmAndClear({
    required String title,
    required String message,
    required Future<void> Function() action,
  }) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: Text(message),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('清理')),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await action();
    } catch (e) {
      debugPrint('StorageSettings: clear failed ($e)');
    }
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('$title完成'), duration: const Duration(milliseconds: 1500)),
    );
    await _scan();
  }

  Future<void> _clearCache() => _confirmAndClear(
        title: '清理工作会话缓存',
        message: '删除本机保存的全部会话缓存(含其他电脑遗留的目录)。不影响电脑端会话,'
            '下次进入会话会重新从电脑端加载。',
        action: () => WorkStore.instance.purgeWorkCache(),
      );

  Future<void> _clearDownloads() => _confirmAndClear(
        title: '清理工作下载',
        message: '删除从工作会话下载到本机的全部文件。电脑端的原文件不受影响,需要时可重新下载。',
        action: () async {
          final override = widget.clearDownloadsOverride;
          if (override != null) {
            await override();
            return;
          }
          final docs = await _docsDir();
          final dir = Directory('${docs.path}/work_downloads');
          if (dir.existsSync()) dir.deleteSync(recursive: true);
        },
      );

  Future<void> _clearHistory() => _confirmAndClear(
        title: '清空发送历史',
        message: '删除全部发送记录与留档图片(与设置 → 发送历史里的清除等效),不影响配对与连接记忆。',
        action: () async {
          await widget.store.clearHistory();
          widget.onChanged();
        },
      );

  Future<void> _clearQueue() => _confirmAndClear(
        title: '清空上传队列',
        message: '删除队列中待上传的照片(小心:这些照片尚未送达电脑端,删除后不可恢复)。',
        action: () => UploadQueue.instance.clear(),
      );

  Future<void> _clearOthers() => _confirmAndClear(
        title: '清理其他应用文件',
        message: '删除 app_flutter 下除上传队列/工作下载/发送历史之外的文件——实测最大的是 '
            'flutter_assets(历史资源副本,当前 release 版从安装包读取资源,不需要它)。'
            '如果你正在用调试版(flutter run),请勿清理。',
        action: () async {
          final docs = await _docsDir();
          for (final e in docs.listSync(followLinks: false)) {
            final name = e.uri.pathSegments.lastWhere((s) => s.isNotEmpty);
            if (name == 'upload_queue' || name == 'work_downloads' || name == 'history') continue;
            try {
              if (e is Directory) {
                e.deleteSync(recursive: true);
              } else if (e is File) {
                e.deleteSync();
              }
            } catch (_) {
              // 单个项被占用:跳过,不中断整轮清理
            }
          }
        },
      );

  Widget _tile({
    required IconData icon,
    required String title,
    required String subtitle,
    required int bytes,
    required VoidCallback onClear,
  }) {
    final colors = PLColors.of(context);
    final empty = bytes == 0;
    return ListTile(
      leading: Icon(icon, color: empty ? colors.textTertiary : colors.textSecondary),
      title: Text(title),
      subtitle: Text(subtitle, style: TextStyle(color: colors.textSecondary, fontSize: 12)),
      trailing: TextButton(
        onPressed: empty ? null : onClear,
        child: Text(empty ? '无数据' : '清理'),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = PLColors.of(context);
    final stats = _stats;
    return Scaffold(
      appBar: AppBar(
        title: const Text('存储管理'),
        actions: [
          IconButton(
            tooltip: '重新统计',
            onPressed: _scanning ? null : () => unawaited(_scan()),
            icon: _scanning
                ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.refresh),
          ),
        ],
      ),
      body: ListView(
        children: [
          Container(
            margin: const EdgeInsets.fromLTRB(16, 12, 16, 8),
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
            decoration: BoxDecoration(
              color: colors.containerBg,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: colors.divider),
            ),
            child: Row(
              children: [
                Icon(Icons.storage_outlined, color: colors.accent),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('本机数据合计', style: TextStyle(color: colors.textSecondary, fontSize: 12)),
                      const SizedBox(height: 2),
                      Text(
                        _scanning ? '统计中…' : formatBytes(stats.total),
                        style: TextStyle(color: colors.textPrimary, fontSize: 20, fontWeight: FontWeight.bold),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SectionHeader('分类占用'),
          _tile(
            icon: Icons.cached_outlined,
            title: '工作会话缓存',
            subtitle: '${stats.cacheComputers} 台电脑 · 用于二次进入快速加载',
            bytes: stats.cacheBytes,
            onClear: () => unawaited(_clearCache()),
          ),
          _tile(
            icon: Icons.download_outlined,
            title: '工作下载',
            subtitle: '${stats.downloadFiles} 个文件 · 会话里下载到本机的产物',
            bytes: stats.downloadBytes,
            onClear: () => unawaited(_clearDownloads()),
          ),
          _tile(
            icon: Icons.image_outlined,
            title: '历史留档图片',
            subtitle: '${stats.historyImages} 张 · 仅「图片留档」模式会保存',
            bytes: stats.historyBytes,
            onClear: () => unawaited(_clearHistory()),
          ),
          _tile(
            icon: Icons.cloud_upload_outlined,
            title: '上传队列',
            subtitle: '${stats.queueItems} 项 · ${stats.queueFiles} 个待传文件',
            bytes: stats.queueBytes,
            onClear: () => unawaited(_clearQueue()),
          ),
          _tile(
            icon: Icons.folder_delete_outlined,
            title: '其他应用文件',
            subtitle: '${stats.otherFiles} 个文件 · Flutter 资源副本 / 调试遗留等',
            bytes: stats.otherBytes,
            onClear: () => unawaited(_clearOthers()),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
            child: Text(
              '清理只影响本机数据,不会改动电脑端会话。上传队列里的照片尚未送达电脑端,清空前请确认。',
              style: TextStyle(color: colors.textTertiary, fontSize: 12, height: 1.4),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 20),
            child: Text(
              '手机发给会话的图片和文件都保存在电脑端 DeepSeek Harness 自己的数据目录'
              '(~/.dsh/attachments/v1,图片与文件各占一个子目录),不在这台手机上,'
              '本页统计不到也清理不到。该目录按设计只增不减——官方明确说明附件永不自动删除,'
              '因此会随使用持续增长。本版本之前从手机只能发图片,落点与处理方式相同;'
              '本版本新增的文件附件同样存在这里。',
              style: TextStyle(color: colors.textTertiary, fontSize: 12, height: 1.4),
            ),
          ),
        ],
      ),
    );
  }
}
