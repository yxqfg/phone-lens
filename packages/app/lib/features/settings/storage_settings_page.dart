import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

import '../../core/api.dart';
import '../../core/global_link.dart' show globalWallpaperPath;
import '../../core/upload_queue.dart';
import '../../core/wallpaper.dart' show removeWallpaper, wallpaperDirName;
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

String _baseName(String path) => path.split(RegExp(r'[\\/]')).last;

/// 递归统计一个目录的总字节数与文件数;目录不存在/不可读返回 (0, 0)。
Future<(int bytes, int files)> measureDir(Directory dir) async {
  var bytes = 0;
  var files = 0;
  if (!dir.existsSync()) return (0, 0);
  try {
    await for (final e in dir.list(recursive: true, followLinks: false)) {
      if (e is! File) continue;
      try {
        // lengthSync:整目录几千个文件时,逐次的 await length() 会让统计
        // 拖到秒级(每个文件一次 microtask 往返)。
        bytes += e.lengthSync();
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
        bytes += e.lengthSync();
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
  /// 会话页壁纸(app_flutter/wallpaper)。单列:它曾是「其他应用文件」的
  /// 一部分,而清理其他应用文件会把它顺手删掉(2026-12-27 用户实测反馈)。
  final int wallpaperBytes;
  final int wallpaperFiles;
  /// app_flutter 下除壁纸/上传队列/工作下载/发送历史之外的文件(实测大头是
  /// flutter_assets 这份历史资源副本;release 从安装包读资源,不需要它)。
  final int otherBytes;
  final int otherFiles;
  /// 系统缓存目录(<data>/cache)递归总量:image_picker 的选图副本、
  /// camera 的中断残留、Flutter 着色器缓存。系统设置的「缓存」一栏就是它,
  /// 之前这一页完全没有统计——46.91MB 对 19.3MB 的差距主要来自这里。
  final int sysCacheBytes;
  final int sysCacheFiles;
  /// cache 下最大的那个一级子项(名字 + 字节)。「缓存」是个黑盒,不说是谁
  /// 占的,用户只能看到一个大数字(实测:相册副本清扫 0 命中时,真凶是引擎
  /// 着色器缓存这类插件之外的目录)。
  final String sysCacheTopName;
  final int sysCacheTopBytes;
  /// dataDir 下既不属于 work_cache 也不属于 app_flutter 的其余部分
  /// (shared_prefs / databases / code_cache / no_backup / files 其余)。
  /// 只展示不清理:那是框架与系统写入的数据。
  final int frameworkBytes;
  final int frameworkFiles;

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
    this.wallpaperBytes = 0,
    this.wallpaperFiles = 0,
    this.otherBytes = 0,
    this.otherFiles = 0,
    this.sysCacheBytes = 0,
    this.sysCacheFiles = 0,
    this.sysCacheTopName = '',
    this.sysCacheTopBytes = 0,
    this.frameworkBytes = 0,
    this.frameworkFiles = 0,
  });

  /// 本机数据合计:业务数据 + 系统缓存 + 框架数据。
  /// 对齐系统设置的「用户数据 + 缓存」(不含 APK/应用大小本身)。
  int get total =>
      cacheBytes +
      downloadBytes +
      historyBytes +
      queueBytes +
      wallpaperBytes +
      otherBytes +
      sysCacheBytes +
      frameworkBytes;
}

/// 存储管理(设置 → 存储管理):按位置列全 PhoneLens 在本机 data 目录里的
/// 占用并支持清理。
///
/// 2026-12-27 起按 **dataDir 全量对账**统计:此前只扫 work_cache 与
/// app_flutter 两个白名单根,系统设置显示「用户数据 67.31MB + 缓存
/// 46.91MB」而这里只报 19.3MB——cache/ 与 files/ 其余部分对用户完全不可见。
/// 现在每个一级位置各占一行(含只读的框架数据),行内直接显示字节数,合计
/// 与系统口径可以对得上。
class StorageSettingsPage extends StatefulWidget {
  final LensStore store;
  final VoidCallback onChanged;

  /// 测试注入:替代真实目录扫描(测试环境 FakeAsync 不驱动文件系统 Future)。
  final Future<StorageStats> Function()? scanOverride;
  /// 测试注入:替代「清理工作下载」的真实删目录动作。
  final Future<void> Function()? clearDownloadsOverride;
  /// 测试注入:替代「清理系统缓存」的真实删目录动作。
  final Future<void> Function()? clearSysCacheOverride;

  /// 测试注入:测试环境没有 path_provider 平台通道。
  final Future<Directory> Function()? supportDirOverride;
  final Future<Directory> Function()? docsDirOverride;
  final Future<Directory> Function()? cacheDirOverride;
  /// 测试注入:dataDir(files 的父目录,框架数据统计的根)。
  final Future<Directory> Function()? dataRootOverride;

  const StorageSettingsPage({
    super.key,
    required this.store,
    required this.onChanged,
    this.scanOverride,
    this.clearDownloadsOverride,
    this.clearSysCacheOverride,
    this.supportDirOverride,
    this.docsDirOverride,
    this.cacheDirOverride,
    this.dataRootOverride,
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

  Future<Directory> _cacheDir() async =>
      widget.cacheDirOverride?.call() ?? getApplicationCacheDirectory();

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
    var wallpaperBytes = 0;
    var wallpaperFiles = 0;
    var otherBytes = 0;
    var otherFiles = 0;
    var sysCacheBytes = 0;
    var sysCacheFiles = 0;
    var sysCacheTopName = '';
    var sysCacheTopBytes = 0;
    var frameworkBytes = 0;
    var frameworkFiles = 0;

    Directory? support;
    Directory? docs;
    try {
      support = await _supportDir();
      // 工作缓存按电脑分目录(每台一份、旧 IP/旧电脑的目录不回收)。
      final root = Directory('${support.path}/work_cache');
      if (root.existsSync()) {
        for (final e in root.listSync(followLinks: false)) {
          if (e is! Directory) continue;
          cacheComputers++;
          cacheBytes += (await measureDir(e)).$1;
        }
      }
    } catch (_) {}

    try {
      docs = await _docsDir();
      (downloadBytes, downloadFiles) = await measureDir(Directory('${docs.path}/work_downloads'));
      (historyBytes, historyImages) = await measureDir(Directory('${docs.path}/history'));
      (queueBytes, queueFiles) = await measureQueueDir(Directory('${docs.path}/upload_queue'));
      // 壁纸单列:它是 app_flutter 的一级目录,但清理「其他应用文件」必须绕过
      // 它(那正是把用户壁纸删掉的 bug)。
      (wallpaperBytes, wallpaperFiles) = await measureDir(Directory('${docs.path}/$wallpaperDirName'));
      for (final e in docs.listSync(followLinks: false)) {
        final name = _baseName(e.path);
        if (name == 'upload_queue' ||
            name == 'work_downloads' ||
            name == 'history' ||
            name == wallpaperDirName) {
          continue;
        }
        final m = await _measureEntity(e);
        otherBytes += m.$1;
        otherFiles += m.$2;
      }
    } catch (_) {}

    // 系统缓存(<data>/cache):image_picker 选图副本、camera 中断残留、
    // 引擎着色器缓存。系统设置「缓存」一栏的数值就是它。
    try {
      final dir = await _cacheDir();
      (sysCacheBytes, sysCacheFiles) = await measureDir(dir);
      if (dir.existsSync()) {
        for (final e in dir.listSync(followLinks: false)) {
          final m = await _measureEntity(e);
          if (m.$1 > sysCacheTopBytes) {
            sysCacheTopBytes = m.$1;
            sysCacheTopName = _baseName(e.path);
          }
        }
      }
    } catch (_) {}

    // 框架数据:dataDir 下除 files 与 cache 之外的,加上 files 下除
    // work_cache 与 app_flutter 之外的。只对 Android 有意义——系统设置对账
    // 的就是这个目录;桌面调试扫父目录只会扫到无关内容。
    final dataRootOverride = widget.dataRootOverride;
    if (support != null && (dataRootOverride != null || Platform.isAndroid)) {
      try {
        final dataRoot = dataRootOverride != null ? await dataRootOverride() : support.parent;
        final docsName = docs == null ? null : _baseName(docs.path);
        for (final e in dataRoot.listSync(followLinks: false)) {
          final name = _baseName(e.path);
          if (name == 'files' || name == 'cache') continue; // 已单独统计
          final m = await _measureEntity(e);
          frameworkBytes += m.$1;
          frameworkFiles += m.$2;
        }
        for (final e in support.listSync(followLinks: false)) {
          final name = _baseName(e.path);
          if (name == 'work_cache' || name == docsName) continue;
          final m = await _measureEntity(e);
          frameworkBytes += m.$1;
          frameworkFiles += m.$2;
        }
      } catch (_) {}
    }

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
      wallpaperBytes: wallpaperBytes,
      wallpaperFiles: wallpaperFiles,
      otherBytes: otherBytes,
      otherFiles: otherFiles,
      sysCacheBytes: sysCacheBytes,
      sysCacheFiles: sysCacheFiles,
      sysCacheTopName: sysCacheTopName,
      sysCacheTopBytes: sysCacheTopBytes,
      frameworkBytes: frameworkBytes,
      frameworkFiles: frameworkFiles,
    );
  }

  Future<(int, int)> _measureEntity(FileSystemEntity e) async {
    try {
      if (e is Directory) return await measureDir(e);
      if (e is File) return (e.lengthSync(), 1);
    } catch (_) {}
    return (0, 0);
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
        message: '删除全部发送记录与留档图片/视频(与设置 → 发送历史里的清除等效),不影响配对与连接记忆。',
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

  Future<void> _clearWallpaper() => _confirmAndClear(
        title: '删除壁纸',
        message: '删除本机安装的会话页背景图,恢复为纯色/磨砂底。不影响电脑端会话,可随时重新选择。',
        action: () async {
          await removeWallpaper(targetDir: await _docsDir());
          await widget.store.setWallpaperPath(null);
          globalWallpaperPath.value = null;
          widget.onChanged();
        },
      );

  Future<void> _clearOthers() => _confirmAndClear(
        title: '清理其他应用文件',
        message: '删除 app_flutter 下除壁纸/上传队列/工作下载/发送历史之外的文件——实测最大的是 '
            'flutter_assets(历史资源副本,当前 release 版从安装包读取资源,不需要它)。'
            '如果你正在用调试版(flutter run),请勿清理。',
        action: () async {
          final docs = await _docsDir();
          for (final e in docs.listSync(followLinks: false)) {
            final name = _baseName(e.path);
            // 壁纸必须保留:它是用户资产,不是调试遗留(旧版把它一起删了)。
            if (name == 'upload_queue' ||
                name == 'work_downloads' ||
                name == 'history' ||
                name == wallpaperDirName) {
              continue;
            }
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

  Future<void> _clearSysCache() => _confirmAndClear(
        title: '清理系统缓存',
        message: '删除 App 的临时文件:相册选图的副本、拍照中断残留、界面着色器缓存。'
            '不影响配对的电脑、会话缓存与发送历史;正在编辑的图片需要重新选择。',
        action: () async {
          final override = widget.clearSysCacheOverride;
          if (override != null) {
            await override();
            return;
          }
          final dir = await _cacheDir();
          if (!dir.existsSync()) return;
          // 保留目录本身,只清内容——引擎与插件会按需重建。
          for (final e in dir.listSync(followLinks: false)) {
            try {
              if (e is Directory) {
                e.deleteSync(recursive: true);
              } else if (e is File) {
                e.deleteSync();
              }
            } catch (_) {}
          }
        },
      );

  Widget _tile({
    required IconData icon,
    required String title,
    required String subtitle,
    required int bytes,
    VoidCallback? onClear,
  }) {
    final colors = PLColors.of(context);
    final empty = bytes == 0;
    return ListTile(
      leading: Icon(icon, color: empty ? colors.textTertiary : colors.textSecondary),
      title: Text(title),
      subtitle: Text(subtitle, style: TextStyle(color: colors.textSecondary, fontSize: 12)),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            empty ? '无数据' : formatBytes(bytes),
            style: TextStyle(color: empty ? colors.textTertiary : colors.textSecondary, fontSize: 12),
          ),
          if (onClear != null) ...[
            const SizedBox(width: 4),
            TextButton(
              onPressed: empty ? null : onClear,
              child: Text('清理'),
            ),
          ],
        ],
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
                      if (!_scanning) ...[
                        const SizedBox(height: 2),
                        Text(
                          '含系统缓存与框架数据 · 对应系统设置的「用户数据 + 缓存」',
                          style: TextStyle(color: colors.textTertiary, fontSize: 11),
                        ),
                      ],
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
            title: '历史留档图片/视频',
            subtitle: '${stats.historyImages} 项 · 仅「图片/视频留档」模式会保存',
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
            icon: Icons.wallpaper_outlined,
            title: '会话页壁纸',
            subtitle: '${stats.wallpaperFiles} 张 · 本机安装的背景图',
            bytes: stats.wallpaperBytes,
            onClear: () => unawaited(_clearWallpaper()),
          ),
          _tile(
            icon: Icons.folder_delete_outlined,
            title: '其他应用文件',
            subtitle: '${stats.otherFiles} 个文件 · Flutter 资源副本 / 调试遗留等',
            bytes: stats.otherBytes,
            onClear: () => unawaited(_clearOthers()),
          ),
          const SectionHeader('系统侧占用'),
          _tile(
            icon: Icons.cleaning_services_outlined,
            title: '系统缓存',
            subtitle: stats.sysCacheTopName.isEmpty
                ? '${stats.sysCacheFiles} 个临时文件 · 相册选图副本 / 拍照残留 / 着色器缓存'
                : '${stats.sysCacheFiles} 个文件 · 最大 ${stats.sysCacheTopName} '
                    '${formatBytes(stats.sysCacheTopBytes)}',
            bytes: stats.sysCacheBytes,
            onClear: () => unawaited(_clearSysCache()),
          ),
          _tile(
            icon: Icons.settings_suggest_outlined,
            title: '系统数据',
            subtitle: '${stats.frameworkFiles} 个文件 · 偏好设置 / 数据库等框架写入,不可清理',
            bytes: stats.frameworkBytes,
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
            child: Text(
              '清理只影响本机数据,不会改动电脑端会话。上传队列里的照片尚未送达电脑端,清空前请确认。'
              '系统缓存可随时清理,App 会按需重建;系统数据由框架维护,不提供清理入口。',
              style: TextStyle(color: colors.textTertiary, fontSize: 12, height: 1.4),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 20),
            child: Text(
              '手机发给会话的图片和文件都保存在电脑端 DeepSeek Harness 自己的数据目录'
              '(~/.dsh/attachments/v1,图片与文件各占一个子目录),不在这台手机上,'
              '本页统计不到也清理不到。该目录按设计只增不减——官方明确说明附件永不自动删除,'
              '因此会随使用持续增长。',
              style: TextStyle(color: colors.textTertiary, fontSize: 12, height: 1.4),
            ),
          ),
        ],
      ),
    );
  }
}
