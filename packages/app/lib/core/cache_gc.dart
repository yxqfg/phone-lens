import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:path_provider/path_provider.dart';

/// image_picker_android 用 `UUID.randomUUID().toString()` 命名复制目录。
final RegExp _uuidDir = RegExp(
  r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
);

/// camera_android 的 `File.createTempFile("CAP"/"REC", ".jpg"/".mp4", cacheDir)`。
final RegExp _cameraTemp = RegExp(
  r'^(CAP|REC)[0-9A-Za-z._-]*\.(jpg|mp4)$',
  caseSensitive: false,
);

String _baseName(FileSystemEntity e) => e.path.split(RegExp(r'[\\/]')).last;

/// 清扫 image_picker / camera_android 留在 cacheDir 的历史临时副本，
/// 返回回收的字节数。
///
/// 只删两类**插件明确产物**，不碰 Flutter 引擎自己的缓存（impeller / skia
/// 等交给引擎管理）：
///  - `<cache>/<uuid>/`：image_picker 的复制目标目录（含其缩放产物）；
///  - `<cache>/CAP*.jpg`、`<cache>/REC*.mp4`：camera 拍照/录像的中断残留
///    （正常路径 App 已删，异常路径才会漏一张）。
///
/// 启动时跑一次即可：这些副本跨进程重启后不再被任何界面引用。
Future<int> sweepTransientCache({Directory? rootOverride}) async {
  Directory dir;
  try {
    dir = rootOverride ?? Directory((await getApplicationCacheDirectory()).path);
  } catch (e) {
    debugPrint('cache_gc: cache dir unavailable ($e)');
    return 0;
  }
  if (!dir.existsSync()) return 0;
  List<FileSystemEntity> entries;
  try {
    entries = dir.listSync(followLinks: false);
  } catch (_) {
    return 0;
  }
  var freed = 0;
  for (final e in entries) {
    final name = _baseName(e);
    final isPickerDir = e is Directory && _uuidDir.hasMatch(name);
    final isCameraTemp = e is File && _cameraTemp.hasMatch(name);
    if (!isPickerDir && !isCameraTemp) continue;
    try {
      freed += await _sizeOf(e);
      if (e is Directory) {
        await e.delete(recursive: true);
      } else {
        await e.delete();
      }
    } catch (_) {
      // 单个条目被占用：跳过，不中断整轮
    }
  }
  if (freed > 0) debugPrint('cache_gc: reclaimed $freed bytes');
  return freed;
}

Future<int> _sizeOf(FileSystemEntity e) async {
  if (e is File) {
    try {
      return e.lengthSync();
    } catch (_) {
      return 0;
    }
  }
  var total = 0;
  try {
    await for (final f in (e as Directory).list(recursive: true, followLinks: false)) {
      if (f is! File) continue;
      try {
        total += f.lengthSync();
      } catch (_) {}
    }
  } catch (_) {}
  return total;
}
