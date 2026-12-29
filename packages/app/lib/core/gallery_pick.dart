import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';

/// 相册选图的「读过即释放」通道。
///
/// image_picker 的 Android 实现把选中的图片复制到
/// `<cacheDir>/<uuid>/<原文件名>`（image_picker_android 的 FileUtils.java），
/// 且插件自身从不清理——每选一次相册就永久留下一份，系统设置的「缓存」
/// 因此只涨不落（2026-12-27 用户实测 46.91MB 缓存，App 内存储页完全看不到）。
/// 调用方经 [readPickedBytes] 读字节，副本随即删除。

String? _cachedRoot;

/// 当前 cache 根（取不到返回 null，仅日志一次）。
Future<String?> cacheDirPath() async {
  if (_cachedRoot != null) return _cachedRoot;
  try {
    _cachedRoot = (await getApplicationCacheDirectory()).path;
  } catch (e) {
    debugPrint('gallery_pick: cache dir unavailable ($e)');
    return null;
  }
  return _cachedRoot;
}

String _norm(String p) => p.replaceAll('\\', '/');

/// 删除 [paths] 中位于 [cacheRoot] 内的文件，返回回收字节数。
///
/// 只认 cache 根**内部**的路径：某些 ROM / iOS 会直接返回相册原图路径，
/// 原图绝不能删。纯函数面，供单测直接驱动。
Future<int> releaseCacheCopies(Iterable<String> paths, String? cacheRoot) async {
  if (cacheRoot == null || cacheRoot.isEmpty) return 0;
  final root = _norm(cacheRoot);
  final prefix = root.endsWith('/') ? root : '$root/';
  var freed = 0;
  for (final raw in paths) {
    if (raw.isEmpty) continue;
    if (!_norm(raw).startsWith(prefix)) continue;
    try {
      final f = File(raw);
      if (!f.existsSync()) continue;
      freed += f.lengthSync();
      await f.delete();
    } catch (_) {
      // 单个文件被占用/已删除：跳过，不中断整轮
    }
  }
  return freed;
}

/// 读取相册选中项的字节，并立刻释放 image_picker 留在 cache 里的副本。
///
/// 读取抛异常也删副本——它是插件的临时复制品，没有保留价值。
Future<Uint8List> readPickedBytes(XFile file) async {
  try {
    return await file.readAsBytes();
  } finally {
    await releaseCacheCopies([file.path], await cacheDirPath());
  }
}
