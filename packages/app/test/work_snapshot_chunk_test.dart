// 需求6 多分片快照回归。
//
// host(bridge sendSnapshot)把大快照按 chunkIndex/chunkTotal 切成多片,每片都
// 带 kind:'full' 与 eventTotal,只有末片带 done。修复前 App 对每片都执行
// full reset(清 _seenSeqs/_pendingEvents + 删缓存),结果 items 只剩最后一片,
// 末片 done 又把残缺事件集 markComplete 封成「完整」——手机端伪丢消息。
//
// 本文件锁死的行为:
//   ① 三片 full → 全部事件合并;cachedMaxSeq = 最后一片最大 seq;仅末片封口
//   ② 缺中间片 → 不封口
//   ③ hasMore:true 的 done 帧 → 不封口
//   ④ 旧 host 单帧(无 chunk 字段、无 done 字段)→ 仍然封口(回归)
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

void main() {
  late Directory tmp;
  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('work_snapshot_chunk_test');
  });
  tearDown(() async {
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  final work = WorkStore.instance;
  final sent = <Map<String, dynamic>>[];
  WorkCache? currentCache;

  Map<String, dynamic> lastSubscribeFrame() =>
      sent.lastWhere((f) => f['type'] == 'session_subscribe', orElse: () => {});

  setUp(() {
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

  /// host 分片帧形状(bridge sendSnapshot):每片都带 kind/chunkIndex/chunkTotal/
  /// eventTotal,只有末片带 done。
  Map<String, dynamic> snapshotFrame({
    required String reqId,
    required List<Map<String, dynamic>> events,
    String? kind = 'full',
    int? chunkIndex,
    int? chunkTotal,
    int? eventTotal,
    int? headSeq,
    bool hasMore = false,
    bool? done,
  }) =>
      {
        'type': 'session_snapshot',
        'sessionId': 'S1',
        'reqId': reqId,
        'hasMore': hasMore,
        if (kind != null) 'kind': kind,
        if (chunkIndex != null) 'chunkIndex': chunkIndex,
        if (chunkTotal != null) 'chunkTotal': chunkTotal,
        if (eventTotal != null) 'eventTotal': eventTotal,
        if (headSeq != null) 'headSeq': headSeq,
        if (done != null) 'done': done,
        'events': events,
      };

  test('① 三片 full 快照:全部事件合并,末片才封口 markComplete', () async {
    await bindCache();
    work.sendSinkForTest = (f) => sent.add(f);
    work.subscribe('S1');
    final reqId = lastSubscribeFrame()['reqId'] as String;

    work.feedFrameForTest(snapshotFrame(
      reqId: reqId,
      chunkIndex: 1,
      chunkTotal: 3,
      eventTotal: 6,
      headSeq: 30,
      events: [userEv(1, 'a'), userEv(2, 'b')],
    ));
    expect(work.items.value.length, 2);
    expect(work.snapshotPhase.value, isNot(WorkSnapshotPhase.done), reason: '片 1/3 不是末片,不得封口');

    work.feedFrameForTest(snapshotFrame(
      reqId: reqId,
      chunkIndex: 2,
      chunkTotal: 3,
      eventTotal: 6,
      headSeq: 30,
      events: [userEv(3, 'c'), userEv(4, 'd')],
    ));
    expect(work.items.value.length, 4, reason: '非首片必须 merge,不能触发重置清空片 1');
    expect(work.snapshotPhase.value, isNot(WorkSnapshotPhase.done));

    work.feedFrameForTest(snapshotFrame(
      reqId: reqId,
      chunkIndex: 3,
      chunkTotal: 3,
      eventTotal: 6,
      headSeq: 30,
      done: true,
      events: [userEv(5, 'e'), userEv(6, 'f')],
    ));
    expect(work.items.value.length, 6, reason: '三片事件全部保留(不得只剩末片)');
    expect(work.snapshotPhase.value, WorkSnapshotPhase.done, reason: '末片 + 分片到齐 → 封口');
    await Future<void>.delayed(const Duration(milliseconds: 80));
    final meta = currentCache!.metaFor('S1');
    expect(meta?.complete, isTrue, reason: '末片封口后缓存标 complete');
    expect(meta?.cachedMaxSeq, 6, reason: 'cachedMaxSeq = 最后一片的最大 seq');
  });

  test('② 缺中间片(收到 1/3、3/3)→ 不封口', () async {
    await bindCache();
    work.sendSinkForTest = (f) => sent.add(f);
    work.subscribe('S1');
    final reqId = lastSubscribeFrame()['reqId'] as String;

    work.feedFrameForTest(snapshotFrame(
      reqId: reqId,
      chunkIndex: 1,
      chunkTotal: 3,
      eventTotal: 6,
      headSeq: 30,
      events: [userEv(1, 'a'), userEv(2, 'b')],
    ));
    work.feedFrameForTest(snapshotFrame(
      reqId: reqId,
      chunkIndex: 3,
      chunkTotal: 3,
      eventTotal: 6,
      headSeq: 30,
      done: true,
      events: [userEv(5, 'e'), userEv(6, 'f')],
    ));
    expect(work.items.value.map((r) => r.seq).toList(), [1, 2, 5, 6]);
    expect(work.snapshotPhase.value, isNot(WorkSnapshotPhase.done), reason: '分片未到齐(chunksAll 不满足)');
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(currentCache!.metaFor('S1')?.complete ?? false, isFalse, reason: '缺片 → 不得 markComplete');
  });

  test('③ hasMore:true 的 done 帧 → 不 markComplete(降级窗口不封口)', () async {
    await bindCache();
    work.sendSinkForTest = (f) => sent.add(f);
    work.subscribe('S1');
    final reqId = lastSubscribeFrame()['reqId'] as String;

    work.feedFrameForTest(snapshotFrame(
      reqId: reqId,
      chunkIndex: 1,
      chunkTotal: 1,
      eventTotal: 2,
      headSeq: 2,
      hasMore: true,
      done: true,
      events: [userEv(1, 'a'), userEv(2, 'b')],
    ));
    expect(work.items.value.length, 2);
    expect(work.hasMoreHistory, isTrue);
    expect(work.snapshotPhase.value, isNot(WorkSnapshotPhase.done), reason: 'hasMore 降级窗口未收敛,不封口');
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(currentCache!.metaFor('S1')?.complete ?? false, isFalse, reason: 'hasMore 窗口不得标 complete');
  });

  test('④ 旧 host 单帧(无 chunk 字段、无 done 字段)→ 仍然封口(回归)', () async {
    await bindCache();
    work.sendSinkForTest = (f) => sent.add(f);
    work.subscribe('S1');
    final reqId = lastSubscribeFrame()['reqId'] as String;

    work.feedFrameForTest(snapshotFrame(
      reqId: reqId,
      kind: null,
      events: [userEv(1, 'a'), userEv(2, 'b')],
    ));
    expect(work.items.value.length, 2);
    expect(work.snapshotPhase.value, WorkSnapshotPhase.done, reason: '旧 host 单帧全量 = 完整,保持旧行为');
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(currentCache!.metaFor('S1')?.complete, isTrue, reason: '单帧全量必须封口,不能把旧 host 打死');
    expect(currentCache!.metaFor('S1')?.cachedMaxSeq, 2);
  });
}
