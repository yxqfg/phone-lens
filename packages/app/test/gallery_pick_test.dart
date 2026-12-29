// image_picker 的 cache 副本释放:只认 cache 根内部路径,相册原图绝不删。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lens_mate/core/gallery_pick.dart';

void main() {
  group('releaseCacheCopies', () {
    test('删除 cache 根内的副本并返回回收字节;根外路径不动', () async {
      final base = await Directory.systemTemp.createTemp('gp_');
      try {
        final cache = Directory('${base.path}/cache')..createSync(recursive: true);
        final gallery = Directory('${base.path}/dcim')..createSync(recursive: true);
        final copy = File('${cache.path}/a.jpg')..writeAsBytesSync(List.filled(10, 0));
        final original = File('${gallery.path}/a.jpg')..writeAsBytesSync(List.filled(20, 0));

        final freed = await releaseCacheCopies([copy.path, original.path], cache.path);

        expect(freed, 10);
        expect(copy.existsSync(), isFalse);
        expect(original.existsSync(), isTrue, reason: '相册原图绝不能删');
      } finally {
        await base.delete(recursive: true);
      }
    });

    test('前缀陷阱:同级 cache2 目录不算 cache 内', () async {
      final base = await Directory.systemTemp.createTemp('gp_prefix_');
      try {
        final cache = Directory('${base.path}/cache')..createSync(recursive: true);
        final sibling = Directory('${base.path}/cache2')..createSync(recursive: true);
        final keep = File('${sibling.path}/b.jpg')..writeAsBytesSync(List.filled(5, 0));

        final freed = await releaseCacheCopies([keep.path], cache.path);

        expect(freed, 0);
        expect(keep.existsSync(), isTrue, reason: '/cache2 不是 /cache 的子路径');
      } finally {
        await base.delete(recursive: true);
      }
    });

    test('cacheRoot 缺失或文件已不存在:返回 0 且不抛', () async {
      expect(await releaseCacheCopies(['whatever.jpg'], null), 0);
      expect(await releaseCacheCopies(['whatever.jpg'], ''), 0);
      expect(await releaseCacheCopies([], 'C:\\temp'), 0);
      expect(await releaseCacheCopies(['C:\\temp\\nope.jpg'], 'C:\\temp'), 0);
    });
  });
}
