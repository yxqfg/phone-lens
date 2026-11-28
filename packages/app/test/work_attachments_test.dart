// 1.2.0 附件缓存:图片像素旁路缓存 + 文件 content block 解析。
//
// 背景(用户真机反馈):手机上发出的图片,本轮对话内可见,答完一轮后变成灰色
// 占位符。根因不是加载失败,而是 durable 事件只带 attachment ref(没有字节),
// 而 bytes 之前只在内存里活一次 refold。修法两层:
//   ① 缓存层新增 `<sid>.assets/` 像素旁路,按 attachmentId 落盘;
//   ② host 新增 attachment_read,bridge 转发给宿主的 sessionController.
//      attachment 拿 base64。
// 本文件锁住 ① 的 IO/生命周期语义,以及 file content block 的解析。
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:lens_mate/core/work_cache.dart';
import 'package:lens_mate/features/work/work_store.dart';

Uint8List png1() => Uint8List.fromList(const [
      0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, // PNG magic
      0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
    ]);

Map<String, dynamic> durableUser(int seq, List<Map<String, dynamic>> content, {String rpc = 'rpc-1'}) => {
      'type': 'user/message',
      'seq': seq,
      'time': 1700000000000 + seq,
      'data': {
        'content': content,
        'source': {'kind': 'user', 'rpcId': rpc},
        'role': 'user',
        'id': 'm-$seq',
      },
    };

Map<String, dynamic> imageBlock(String id, {String name = 'IMG_1.jpg'}) => {
      'type': 'image',
      'attachment': {
        'attachmentId': id,
        'mediaType': 'image/jpeg',
        'bytes': 2048,
        'width': 1600,
        'height': 1200,
        'name': name,
      },
    };

Map<String, dynamic> fileBlock(String id, {String name = '报告.pdf', int bytes = 4096}) => {
      'type': 'file',
      'attachment': {'attachmentId': id, 'name': name, 'bytes': bytes},
    };

void main() {
  late Directory tmp;
  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('work_assets_test');
  });
  tearDown(() async {
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  WorkCache newCache({int? maxTotalBytes, int? maxSessions}) => WorkCache(
        rootOverride: tmp,
        maxTotalBytes: maxTotalBytes ?? 64 * 1024 * 1024,
        maxSessions: maxSessions ?? 50,
      );

  group('资产缓存 IO', () {
    test('① writeAsset/readAsset 往返 + 计入 stats 与 assetBytes', () async {
      final cache = newCache();
      await cache.init('sA');
      await cache.append('sess1', [durableUser(1, [imageBlock('att-1')])]);
      await cache.markComplete('sess1', headSeq: 1);

      final written = await cache.writeAsset('sess1', 'att-1', png1());
      expect(written, isTrue, reason: '首次写入应真正落盘');
      final got = await cache.readAsset('sess1', 'att-1');
      expect(got, isNotNull);
      expect(got!.length, png1().length);

      // 字节计入资产账与存储统计——不并入就会变成 LRU 看不见的隐形膨胀
      expect(cache.assetBytesOf('sess1'), png1().length);
      final stats = cache.stats();
      expect(stats.totalBytes, greaterThanOrEqualTo(png1().length));
    });

    test('② 内容寻址幂等:同 id 重复写不再落盘', () async {
      final cache = newCache();
      await cache.init('sA');
      await cache.append('sess1', [durableUser(1, [imageBlock('att-1')])]);
      await cache.markComplete('sess1', headSeq: 1);

      expect(await cache.writeAsset('sess1', 'att-1', png1()), isTrue);
      expect(await cache.writeAsset('sess1', 'att-1', png1()), isFalse,
          reason: '同一个 attachmentId 是同一份字节,重写无意义');
    });

    test('③ 未命中返回 null(调用方据此回源 host)', () async {
      final cache = newCache();
      await cache.init('sA');
      await cache.append('sess1', [durableUser(1, [imageBlock('att-1')])]);
      await cache.markComplete('sess1', headSeq: 1);

      expect(await cache.readAsset('sess1', 'att-unknown'), isNull);
      expect(await cache.readAsset('no-such-session', 'att-1'), isNull);
    });

    test('④ 删会话级联删像素目录(不留孤儿)', () async {
      final cache = newCache();
      await cache.init('sA');
      await cache.append('sess1', [durableUser(1, [imageBlock('att-1')])]);
      await cache.markComplete('sess1', headSeq: 1);
      await cache.writeAsset('sess1', 'att-1', png1());
      final assetsDir = Directory('${tmp.path}/sA/sess1.assets');
      expect(assetsDir.existsSync(), isTrue);

      await cache.delete('sess1');
      expect(assetsDir.existsSync(), isFalse, reason: '删会话必须把像素一起带走');
      expect(await cache.readAsset('sess1', 'att-1'), isNull);
    });

    test('⑤ 资产字节参与 LRU:超上限时按最旧淘汰整会话', () async {
      // 事件日志压缩后只有一百来字节,上限留在它之上、两份像素之下——这样
      // 只有「像素计入总账」才会触发淘汰(计入前不淘汰本身就是要锁的行为)。
      final cache = newCache(maxTotalBytes: 1500);
      await cache.init('sA');
      for (final sid in ['old', 'new']) {
        await cache.append(sid, [durableUser(1, [imageBlock('att-$sid')], rpc: 'rpc-$sid')]);
        await cache.markComplete(sid, headSeq: 1);
      }
      expect(cache.cachedSessionIds().length, 2, reason: '仅事件日志时不该超限');

      // 让 old 变旧
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await cache.load('new');

      final big = Uint8List(800)..fillRange(0, 800, 7);
      await cache.writeAsset('old', 'att-old', big);
      expect(cache.cachedSessionIds().length, 2, reason: '单份像素仍在上限内');

      await cache.writeAsset('new', 'att-new', big);
      final alive = cache.cachedSessionIds();
      expect(alive.length, 1, reason: '像素字节必须计入 LRU 总账');
      expect(alive, ['new'], reason: '按 lastAccessAt 淘汰最旧的 old');
      expect(Directory('${tmp.path}/sA/old.assets').existsSync(), isFalse,
          reason: '被淘汰会话的像素目录必须一起删');
      expect(Directory('${tmp.path}/sA/new.assets').existsSync(), isTrue);
    });

    test('⑥ 孤儿清理:只剩像素目录、日志没了 → 整片收走', () async {
      final cache = newCache();
      await cache.init('sA');
      // 手工造一个只有像素目录、没有 events/meta 的孤儿
      final orphan = Directory('${tmp.path}/sA/ghost.assets')..createSync(recursive: true);
      File('${orphan.path}/att-x').writeAsBytesSync(png1());
      expect(orphan.existsSync(), isTrue);

      // 重新 init 触发 _clearOrphans
      await cache.init('sB');
      await cache.init('sA');
      expect(Directory('${tmp.path}/sA/ghost.assets').existsSync(), isFalse,
          reason: '会话日志不存在时像素目录是纯孤儿');
    });
  });

  group('durable content 解析', () {
    test('⑦ image block 带全 ref 字段;file block 单独成列', () {
      final ev = durableUser(1, [
        {'type': 'text', 'text': '看这两份'},
        imageBlock('att-img', name: '截图.png'),
        fileBlock('att-doc', name: 'spec.pdf', bytes: 12345),
      ]);
      final parsed = WorkStore.instance
          .debugParseMessagePartsForTest(ev['data'] as Map<String, dynamic>);
      expect(parsed.$1, ['看这两份']);
      expect(parsed.$2.length, 1);
      expect(parsed.$2.first.attachmentId, 'att-img');
      expect(parsed.$2.first.mediaType, 'image/jpeg');
      expect(parsed.$2.first.size, 2048);
      expect(parsed.$2.first.width, 1600);
      expect(parsed.$2.first.name, '截图.png');
      expect(parsed.$3.length, 1);
      expect(parsed.$3.first.attachmentId, 'att-doc');
      expect(parsed.$3.first.name, 'spec.pdf');
      expect(parsed.$3.first.size, 12345);
      expect(parsed.$3.first.ext, 'pdf');
    });

    test('⑧ WorkImage.durableRef 形状与 attachment_read 请求一致', () {
      final img = WorkImage(
        name: 'a.jpg',
        attachmentId: 'att-1',
        mediaType: 'image/jpeg',
        size: 10,
        width: 4,
        height: 3,
      );
      final ref = img.durableRef!;
      expect(ref['attachmentId'], 'att-1');
      expect(ref['mediaType'], 'image/jpeg');
      expect(ref['bytes'], 10);
      expect(ref['width'], 4);
      expect(ref['height'], 3);
      expect(ref['name'], 'a.jpg');

      // 没有 attachmentId 的乐观行不得伪造一个空 ref
      expect(WorkImage(name: 'b.jpg', bytes: png1()).durableRef, isNull);
    });

    test('⑨ 文件大小标签与扩展名', () {
      expect(WorkFileAttachment(name: 'a.PDF', size: 1024).ext, 'pdf');
      expect(WorkFileAttachment(name: 'noext', size: 1).ext, '');
      expect(WorkFileAttachment(name: 'a.pdf', size: 0).sizeLabel, '');
      expect(WorkFileAttachment(name: 'a.pdf', size: 512).sizeLabel, '512 B');
      expect(WorkFileAttachment(name: 'a.pdf', size: 2048).sizeLabel, '2.0 KB');
      expect(WorkFileAttachment(name: 'a.pdf', size: 5 * 1024 * 1024).sizeLabel, '5.0 MB');
    });
  });
}
