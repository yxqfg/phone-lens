// 需求6:会话本地缓存 + 增量同步 对账单测。
//
// IO 组(WorkCache,rootOverride 注入临时目录,不起 socket):
//   - append/load 往返(seq 升序、live 帧过滤)
//   - meta/index 更新(cachedMaxSeq/eventCount/bytes/complete/stats)
//   - LRU 淘汰(maxSessions=2,按 lastAccessAt)
//   - delete(归档删除路径)
//   - schemaVersion 整目录作废 / foldVersion 单会话作废
//
// store 组(WorkStore.instance + feedFrameForTest,对账规则):
//   - 无缓存 → 全量订阅(不带 sinceSeq),full 帧 markComplete
//   - 有完整缓存 → hydrate 灌 items + 订阅带 sinceSeq,delta 帧合并
//   - anchor 与缓存同 seq 条目 type/time 不符 → distrust;帧为 delta 时不得
//     用本帧重建,而是重发一次不带 sinceSeq 的全量订阅
//   - reset==true → 清内存重建;headSeq 倒退且帧为 delta → 同样重发全量
//   - 帧 reqId 与当前订阅不符(代际/旧订阅迟到帧) → 丢弃
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:lens_mate/core/work_cache.dart';
import 'package:lens_mate/features/work/work_store.dart';

Map<String, dynamic> userEv(int seq, String text, {int? time}) => {
      'type': 'user/message',
      'seq': seq,
      'time': time ?? 1700000000000 + seq,
      'data': {
        'content': [
          {'type': 'text', 'text': text},
        ],
        'source': {'kind': 'user', 'rpcId': 'rpc-$seq'},
        'role': 'user',
        'id': 'm-$seq',
      },
    };

Map<String, dynamic> liveEv(String text) => {
      'type': 'user/message',
      'seq': -1,
      'time': 1700000000000,
      'data': {
        'message': {
          'role': 'user',
          'content': [
            {'type': 'text', 'text': text},
          ],
          'source': {'kind': 'user', 'rpcId': 'live-rpc'},
        },
      },
    };

void main() {
  late Directory tmp;
  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('work_cache_test');
  });
  tearDown(() async {
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  WorkCache newCache({int? maxSessions}) =>
      WorkCache(rootOverride: tmp, maxSessions: maxSessions ?? 50);

  group('WorkCache IO', () {
    test('① append/load 往返:seq 升序、meta complete、live 帧不落盘', () async {
      final cache = newCache();
      await cache.init('k1');
      await cache.append('S1', [userEv(2, 'b'), userEv(1, 'a'), liveEv('live')]);
      await cache.markComplete('S1', headSeq: 2, title: 't1', cwd: '/w');

      final fresh = newCache();
      await fresh.init('k1');
      final snap = await fresh.load('S1');
      expect(snap, isNotNull, reason: 'markComplete 立即落盘,新实例必须能读回');
      expect(snap!.events.map((e) => e['seq']), [1, 2], reason: '乱序 append 后按 seq 升序读回');
      expect(snap.events.any((e) => (e['seq'] as num).toInt() < 0), isFalse, reason: 'seq=-1 的 live 帧永不落盘');
      expect(snap.meta.complete, isTrue);
      expect(snap.meta.cachedMaxSeq, 2);
      expect(snap.meta.headSeq, 2);
      expect(snap.meta.title, 't1');
      expect(snap.meta.cwd, '/w');
      await cache.dispose();
      await fresh.dispose();
    });

    test('② meta/index 更新:eventCount/bytes/stats 汇总', () async {
      final cache = newCache();
      await cache.init('k1');
      await cache.append('S1', [userEv(1, 'a'), userEv(2, 'b')]);
      await cache.markComplete('S1', headSeq: 2);
      final meta = cache.metaFor('S1');
      expect(meta, isNotNull);
      expect(meta!.eventCount, 2);
      expect(meta.bytes, greaterThan(0), reason: 'gzip 落盘后 bytes 必须回填');
      expect(cache.stats().sessions, 1);
      expect(cache.stats().totalBytes, meta.bytes);

      final fresh = newCache();
      await fresh.init('k1');
      expect(fresh.metaFor('S1')?.bytes, meta.bytes, reason: 'index.json 汇总在实例间持久');
      await cache.dispose();
      await fresh.dispose();
    });

    test('③ LRU 淘汰:超过 maxSessions 按 lastAccessAt 删最旧', () async {
      final cache = newCache(maxSessions: 2);
      await cache.init('k1');
      await cache.append('A', [userEv(1, 'a')]);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      await cache.append('B', [userEv(1, 'b')]);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      await cache.append('C', [userEv(1, 'c')]);
      await cache.markComplete('C');
      await cache.evictLRU();
      expect(cache.cachedSessionIds().contains('A'), isFalse, reason: '最久未访问的 A 被淘汰');
      expect(cache.cachedSessionIds().contains('B'), isTrue);
      expect(cache.cachedSessionIds().contains('C'), isTrue);
      expect(await cache.load('A'), isNull, reason: '被淘汰会话文件已删');
      await cache.dispose();
    });

    test('④ delete(归档删除):文件与 index 一并清掉', () async {
      final cache = newCache();
      await cache.init('k1');
      await cache.append('S1', [userEv(1, 'a')]);
      await cache.markComplete('S1');
      expect(File('${tmp.path}/k1/S1.ndjson.gz').existsSync(), isTrue);
      await cache.delete('S1');
      expect(File('${tmp.path}/k1/S1.ndjson.gz').existsSync(), isFalse);
      expect(File('${tmp.path}/k1/S1.meta.json').existsSync(), isFalse);
      expect(cache.metaFor('S1'), isNull);
      expect(cache.stats().sessions, 0);
      await cache.dispose();
    });

    test('⑤ schemaVersion 不匹配 → 整目录作废', () async {
      final cache = newCache();
      await cache.init('k1');
      await cache.append('S1', [userEv(1, 'a')]);
      await cache.markComplete('S1');
      // 手写一个未来 schema 的 index
      await File('${tmp.path}/k1/index.json').writeAsString(
        '{"schemaVersion":999,"sessions":{}}',
      );
      final fresh = newCache();
      await fresh.init('k1');
      expect(await fresh.load('S1'), isNull, reason: 'schema 不匹配整目录作废,会话不可读');
      expect(File('${tmp.path}/k1/S1.ndjson.gz').existsSync(), isFalse);
      await cache.dispose();
      await fresh.dispose();
    });

    test('⑥ foldVersion 不匹配 → 单会话作废', () async {
      final cache = newCache();
      await cache.init('k1');
      await cache.append('S1', [userEv(1, 'a')]);
      await cache.append('S2', [userEv(1, 'b')]);
      await cache.markComplete('S1');
      await cache.markComplete('S2');
      // 只把 S1 的 meta foldVersion 改成未来值
      final metaFile = File('${tmp.path}/k1/S1.meta.json');
      final raw = (await metaFile.readAsString()).replaceAll('"foldVersion":1', '"foldVersion":42');
      await metaFile.writeAsString(raw);
      final fresh = newCache();
      await fresh.init('k1');
      expect(await fresh.load('S1'), isNull, reason: 'fold 语义变了,该会话作废');
      expect(await fresh.load('S2'), isNotNull, reason: '其他会话不受影响');
      await cache.dispose();
      await fresh.dispose();
    });

    test('⑦ 损坏文件 → load 返回 null 并删除残档(不抛异常)', () async {
      final cache = newCache();
      await cache.init('k1');
      final bad = File('${tmp.path}/k1/S1.ndjson.gz');
      await bad.writeAsBytes([1, 2, 3, 4], flush: true);
      expect(await cache.load('S1'), isNull);
      expect(bad.existsSync(), isFalse, reason: '损坏残档应被清理');
      await cache.dispose();
    });

    test('⑧ events 文件损坏后 append:不得把旧 complete meta 写回', () async {
      final cache = newCache();
      await cache.init('k1');
      await cache.append('S1', [userEv(1, 'a'), userEv(2, 'b')]);
      await cache.markComplete('S1', headSeq: 2);
      await cache.dispose();

      // 破坏 events 文件,complete meta 仍在 index/meta 里
      await File('${tmp.path}/k1/S1.ndjson.gz').writeAsBytes([1, 2, 3, 4], flush: true);
      final fresh = newCache();
      await fresh.init('k1');
      expect(fresh.metaFor('S1')?.complete, isTrue, reason: '前置:损坏前该会话是 complete');

      await fresh.append('S1', [userEv(3, 'c')]);
      final meta = fresh.metaFor('S1');
      expect(meta, isNotNull);
      expect(meta!.complete, isFalse, reason: 'events 解不出 → 旧 complete 作废,不得写回');
      expect(meta.cachedMaxSeq, 3, reason: '缓存只剩本次 append 的事件,不得沿用旧 cachedMaxSeq');
      expect(await fresh.load('S1'), isNotNull);
      await fresh.dispose();
    });

    test('⑨ 同 seq 重复 append:落盘/回读按 seq 去重,内容取最后', () async {
      final cache = newCache();
      await cache.init('k1');
      await cache.append('S1', [userEv(1, 'a'), userEv(2, 'b')]);
      await cache.markComplete('S1', headSeq: 2);
      await cache.append('S1', [userEv(2, 'b2')]);
      await cache.append('S1', [userEv(1, 'a2')]);
      await cache.flushAll();

      String textOf(Map<String, dynamic> e) =>
          (((e['data'] as Map)['content'] as List).first as Map)['text'] as String;

      // 回读(新实例):每个 seq 只出现一次,升序,内容取最后写入
      final reader = newCache();
      await reader.init('k1');
      final snap = await reader.load('S1');
      expect(snap, isNotNull);
      expect(snap!.events.map((e) => (e['seq'] as num).toInt()), [1, 2], reason: '同 seq 去重后升序');
      expect(textOf(snap.events[0]), 'a2', reason: '同 seq 取最后出现的那条');
      expect(textOf(snap.events[1]), 'b2', reason: '同 seq 取最后出现的那条');
      await reader.dispose();

      // 落盘(直接读文件行数)同样去重
      final gz = await File('${tmp.path}/k1/S1.ndjson.gz').readAsBytes();
      final lines = utf8.decode(gzip.decode(gz)).split('\n').where((l) => l.isNotEmpty).toList();
      expect(lines.length, 2, reason: 'events 文件里每个 seq 只有一行');
      expect((jsonDecode(lines[0]) as Map)['seq'], 1);
      expect((jsonDecode(lines[1]) as Map)['seq'], 2);
      await cache.dispose();
    });

    test('⑩ delete 与 debounce flush 竞态:文件不复活', () async {
      final cache = newCache();
      await cache.init('k1');
      // 先种 complete 缓存:append 的 _ensureMem 会走 load(存在 await 窗口)
      await cache.append('S1', [userEv(1, 'a')]);
      await cache.markComplete('S1', headSeq: 1);
      final eventsFile = File('${tmp.path}/k1/S1.ndjson.gz');
      expect(eventsFile.existsSync(), isTrue);
      // append 后立刻 delete(不 await append):在途读盘/写盘都不得复活文件
      final pending = cache.append('S1', [userEv(2, 'b')]);
      await cache.delete('S1');
      await pending;
      expect(eventsFile.existsSync(), isFalse, reason: 'delete 返回时文件已删');
      await Future<void>.delayed(const Duration(milliseconds: 1000));
      expect(eventsFile.existsSync(), isFalse, reason: 'delete 之后的 debounce flush 不得复活文件');
      expect(await cache.load('S1'), isNull);
      await cache.dispose();
    });

    test('⑪ markComplete 仅 meta 变化 → 不重写 events 文件(P1 写放大)', () async {
      final cache = newCache();
      await cache.init('k1');
      await cache.append('S1', [userEv(1, 'a'), userEv(2, 'b')]);
      await cache.markComplete('S1', headSeq: 2);
      final eventsFile = File('${tmp.path}/k1/S1.ndjson.gz');
      final eventsMtime = eventsFile.lastModifiedSync();
      final cachedAt1 = cache.metaFor('S1')!.cachedAt;
      await Future<void>.delayed(const Duration(milliseconds: 20));
      // 事件未变(无 append)、complete 已为 true、headSeq 未变大 → 只写 meta
      await cache.markComplete('S1', headSeq: 2, title: 't2');
      final meta = cache.metaFor('S1')!;
      expect(meta.title, 't2');
      expect(meta.complete, isTrue);
      expect(meta.cachedAt, greaterThan(cachedAt1), reason: 'meta 确实重写了');
      expect(eventsFile.lastModifiedSync(), eventsMtime, reason: 'events 文件不得重写');

      final reader = newCache();
      await reader.init('k1');
      final snap = await reader.load('S1');
      expect(snap?.events.length, 2, reason: '跳过 events 重写不得损坏日志');
      expect(snap?.meta.title, 't2', reason: 'meta 文件的 title 已落盘');
      await reader.dispose();
      await cache.dispose();
    });
  });

  group('WorkStore 对账', () {
    final work = WorkStore.instance;
    final sent = <Map<String, dynamic>>[];
    WorkCache? currentCache;

    Map<String, dynamic> lastSubscribeFrame() =>
        sent.lastWhere((f) => f['type'] == 'session_subscribe', orElse: () => {});

    setUp(() async {
      sent.clear();
    });

    Future<void> bindCache() async {
      await currentCache?.dispose();
      final c = WorkCache(rootOverride: tmp);
      await c.init('k1');
      work.debugUseCacheForTest(c);
      currentCache = c;
    }

    tearDown(() async {
      work.sendSinkForTest = null;
      work.detach();
      await currentCache?.dispose();
      currentCache = null;
    });

    test('① 无缓存 → 全量订阅(不带 sinceSeq);full 帧合并并 markComplete', () async {
      await bindCache();
      work.sendSinkForTest = (f) => sent.add(f);
      work.subscribe('S1');
      final sub = lastSubscribeFrame();
      expect(sub['sessionId'], 'S1');
      expect(sub.containsKey('sinceSeq'), isFalse, reason: '无缓存 → 现行全量,不带 sinceSeq');
      final reqId = sub['reqId'] as String;
      work.feedFrameForTest({
        'type': 'session_snapshot',
        'sessionId': 'S1',
        'reqId': reqId,
        'kind': 'full',
        'headSeq': 2,
        'events': [userEv(1, 'a'), userEv(2, 'b')],
        'hasMore': false,
      });
      expect(work.items.value.length, 2);
      expect(work.snapshotPhase.value, WorkSnapshotPhase.done);
      // done + ownsFull → 缓存标完整
      await Future<void>.delayed(const Duration(milliseconds: 60));
      final meta = currentCache!.metaFor('S1');
      expect(meta?.complete, isTrue, reason: 'full 帧完成后缓存必须标 complete');
      expect(meta?.cachedMaxSeq, 2);
    });

    test('② 有完整缓存 → hydrate 灌 items + 订阅带 sinceSeq;delta 帧增量合并', () async {
      await bindCache();
      await currentCache!.append('S1', [userEv(1, 'a'), userEv(2, 'b'), userEv(3, 'c')]);
      await currentCache!.markComplete('S1', headSeq: 3);
      work.sendSinkForTest = (f) => sent.add(f);
      work.subscribe('S1');
      // hydrate 是异步 load(isolate),等它完成
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(work.items.value.length, 3, reason: '缓存灌入后 items 立即可见(不显示全量转圈)');
      expect(work.loadingSnapshot.value, isFalse, reason: '有内容即撤 loading');
      final sub = lastSubscribeFrame();
      expect(sub['sinceSeq'], 3, reason: '订阅始终带缓存头部 sinceSeq');
      final reqId = sub['reqId'] as String;
      // delta 帧:锚点匹配 → 正常增量
      work.feedFrameForTest({
        'type': 'session_snapshot',
        'sessionId': 'S1',
        'reqId': reqId,
        'kind': 'delta',
        'headSeq': 4,
        'done': true,
        'anchor': {'seq': 2, 'type': 'user/message', 'time': userEv(2, 'b')['time']},
        'events': [userEv(4, 'd')],
      });
      expect(work.items.value.length, 4, reason: 'delta 增量合并,不重建');
      expect(work.snapshotPhase.value, WorkSnapshotPhase.done);
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(currentCache!.metaFor('S1')?.cachedMaxSeq, 4, reason: '增量事件落缓存');
    });

    test('③ anchor 与缓存同 seq 条目 time 不符 → 重发全量订阅,delta 不当重建基线', () async {
      await bindCache();
      await currentCache!.append('S1', [userEv(1, 'a'), userEv(2, 'b')]);
      await currentCache!.markComplete('S1', headSeq: 2);
      work.sendSinkForTest = (f) => sent.add(f);
      work.subscribe('S1');
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(work.items.value.length, 2);
      final firstReqId = (lastSubscribeFrame()['reqId']) as String;
      expect(lastSubscribeFrame()['sinceSeq'], 2);
      work.feedFrameForTest({
        'type': 'session_snapshot',
        'sessionId': 'S1',
        'reqId': firstReqId,
        'kind': 'delta',
        'anchor': {
          'seq': 2,
          'type': 'user/message',
          'time': 1111111111, // 与缓存里 seq2 的 time 不符 → 分叉
        },
        'events': [userEv(9, 'fresh')],
        'done': true,
      });
      // 修复2:本帧是 delta,它不含前缀,拿它重建 = 前缀永久丢失。
      // 正确动作 = 丢弃本帧 + 重发一次不带 sinceSeq 的全量订阅。
      expect(work.items.value.length, 2, reason: '本帧 delta 不得当作重建基线(items 保持不变)');
      expect(work.items.value.any((r) => r.seq == 9), isFalse, reason: '本帧事件被丢弃');
      final resub = lastSubscribeFrame();
      expect(resub['sessionId'], 'S1');
      expect(resub.containsKey('sinceSeq'), isFalse, reason: 'distrust 且帧为 delta → 重发不带 sinceSeq 的全量订阅');
      expect(resub['reqId'], isNot(firstReqId), reason: '重发用新 reqId');
      expect(currentCache!.metaFor('S1'), isNull, reason: '旧缓存已删;本帧不得封成 complete');
    });

    test('④ reset==true → 清内存重建;headSeq 倒退的 delta 帧 → 重发全量', () async {
      await bindCache();
      work.sendSinkForTest = (f) => sent.add(f);
      work.subscribe('S1');
      var reqId = (lastSubscribeFrame()['reqId']) as String;
      work.feedFrameForTest({
        'type': 'session_snapshot',
        'sessionId': 'S1',
        'reqId': reqId,
        'events': [userEv(1, 'a'), userEv(2, 'b')],
      });
      expect(work.items.value.length, 2);
      // reset 帧:host 权威声明 full → 清内存,只留本帧事件(仍按本帧重建)
      work.feedFrameForTest({
        'type': 'session_snapshot',
        'sessionId': 'S1',
        'reqId': reqId,
        'reset': true,
        'events': [userEv(5, 'e')],
        'done': true,
      });
      expect(work.items.value.length, 1);
      expect((work.items.value.first).seq, 5);

      // 攒到 seq7,再来一个 headSeq=2 的 delta 帧 → distrust:
      // 帧本身是 delta → 不得用它重建,重发全量订阅并丢弃本帧。
      reqId = (lastSubscribeFrame()['reqId']) as String;
      work.feedFrameForTest({
        'type': 'session_snapshot',
        'sessionId': 'S1',
        'reqId': reqId,
        'events': [userEv(6, 'f'), userEv(7, 'g')],
      });
      expect(work.items.value.length, 3);
      work.feedFrameForTest({
        'type': 'session_snapshot',
        'sessionId': 'S1',
        'reqId': reqId,
        'kind': 'delta',
        'headSeq': 2, // < 本地 max(7) → 不可信
        'events': [userEv(8, 'h')],
        'done': true,
      });
      expect(work.items.value.length, 3, reason: 'headSeq 倒退 + delta 帧 → 本帧丢弃,items 保持');
      expect(work.items.value.any((r) => r.seq == 8), isFalse);
      final resub = lastSubscribeFrame();
      expect(resub.containsKey('sinceSeq'), isFalse, reason: '重发不带 sinceSeq 的全量订阅');
      expect(currentCache!.metaFor('S1'), isNull, reason: '旧缓存已删,本帧不封口');
    });

    test('⑤ 帧 reqId 与当前订阅不符 → 丢弃(旧订阅迟到帧)', () async {
      await bindCache();
      work.sendSinkForTest = (f) => sent.add(f);
      work.subscribe('S1');
      work.feedFrameForTest({
        'type': 'session_snapshot',
        'sessionId': 'S1',
        'reqId': 'stale-req-id',
        'events': [userEv(1, 'a')],
      });
      expect(work.items.value, isEmpty, reason: 'reqId 对账不符的帧必须丢弃');
      final reqId = (lastSubscribeFrame()['reqId']) as String;
      work.feedFrameForTest({
        'type': 'session_snapshot',
        'sessionId': 'S1',
        'reqId': reqId,
        'events': [userEv(1, 'a')],
      });
      expect(work.items.value.length, 1);
    });

    test('⑥ 旧 host(无 reqId/kind)帧 → 放行并按全量合并', () async {
      await bindCache();
      work.sendSinkForTest = (f) => sent.add(f);
      work.subscribe('S1');
      work.feedFrameForTest({
        'type': 'session_snapshot',
        'sessionId': 'S1',
        'events': [userEv(1, 'a'), userEv(2, 'b')],
      });
      expect(work.items.value.length, 2, reason: '旧 host 帧无 reqId → 不做代际对账,直接合并');
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(currentCache!.metaFor('S1')?.complete, isTrue, reason: '单帧无分片 = done → markComplete');
    });
  });
}
