// 启动清扫:只删 image_picker 的 uuid 复制目录与 camera 的 CAP/REC 残留,
// 引擎缓存与其它文件一律不动。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lens_mate/core/cache_gc.dart';

void main() {
  test('只删 uuid 目录与 CAP/REC 残留,保留引擎缓存与其它文件', () async {
    final root = await Directory.systemTemp.createTemp('cgc_');
    try {
      final pickerDir = Directory('${root.path}/550e8400-e29b-41d4-a716-446655440000')
        ..createSync(recursive: true);
      File('${pickerDir.path}/copy.jpg').writeAsBytesSync(List.filled(30, 0));
      File('${root.path}/CAP123.jpg').writeAsBytesSync(List.filled(20, 0));
      File('${root.path}/REC9.mp4').writeAsBytesSync(List.filled(5, 0));
      // 以下都不该被删:
      File('${root.path}/impeller/shader.bin')
        ..createSync(recursive: true)
        ..writeAsBytesSync(List.filled(7, 0));
      File('${root.path}/not-a-uuid/copy.jpg')
        ..createSync(recursive: true)
        ..writeAsBytesSync(List.filled(9, 0));
      File('${root.path}/notes.txt').writeAsStringSync('keep');

      final freed = await sweepTransientCache(rootOverride: root);

      expect(freed, 55, reason: '30 + 20 + 5');
      expect(pickerDir.existsSync(), isFalse, reason: 'image_picker 复制目录应整体删除');
      expect(File('${root.path}/CAP123.jpg').existsSync(), isFalse);
      expect(File('${root.path}/REC9.mp4').existsSync(), isFalse);
      expect(File('${root.path}/impeller/shader.bin').existsSync(), isTrue,
          reason: '引擎自己的缓存不归它管');
      expect(File('${root.path}/not-a-uuid/copy.jpg').existsSync(), isTrue,
          reason: '非 uuid 目录不匹配 image_picker');
      expect(File('${root.path}/notes.txt').existsSync(), isTrue);
    } finally {
      await root.delete(recursive: true);
    }
  });

  test('根目录不存在:返回 0', () async {
    final missing = Directory(
        '${Directory.systemTemp.path}/cgc_missing_${DateTime.now().microsecondsSinceEpoch}');
    expect(await sweepTransientCache(rootOverride: missing), 0);
  });
}
