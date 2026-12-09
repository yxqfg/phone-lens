// 需求 A4 问题 7(store 层):重进会话后进行中的任务必须完整恢复。
// 复现口径:退出当前会话(leaveSession)→ 重新 subscribe → 宿主按订阅回放
// durable 事件 + 继续推 live 流。断言:
// · 主折叠「有详情」可展开(blocks 非空);
// · 过程块与次级输出都还在,顺序正确;
// · 重进后继续到达的 live delta 仍能写进对应块(流式不因重进中断);
// · 任务已结束(durable 定稿)与切换别的会话再切回不被修复搞坏。
import 'package:flutter_test/flutter_test.dart';

import 'package:lens_mate/features/work/work_store.dart';

void main() {
  final work = WorkStore.instance;

  tearDown(() {
    work.sendSinkForTest = null;
    work.detach();
  });

  Map<String, dynamic> event(int seq, String type, Map<String, dynamic> data) =>
      {'type': type, 'seq': seq, 'time': 1700000000000 + seq, 'data': data};

  void ingest(int seq, String type, Map<String, dynamic> data) =>
      work.debugIngestEventForTest(event(seq, type, data));

  List<WorkTurnGroup> groups() => [
    for (final r in work.items.value)
      if (r.kind == 'turnGroup' && r.group != null) r.group!,
  ];

  WorkTurnGroup groupOf(String key) => groups().firstWhere((g) => g.key == key);

  void streamStart(String sid, int turn, int step) => work.feedFrameForTest({
    'type': 'stream_frame',
    'sessionId': sid,
    'frame': {
      'type': 'start',
      'attemptId': 'a$turn-$step',
      'revision': 1,
      'turn': turn,
      'step': step,
    },
  });

  void reasoningChunk(String sid, String text) => work.feedFrameForTest({
    'type': 'stream_frame',
    'sessionId': sid,
    'frame': {
      'type': 'chunk',
      'chunk': {'type': 'reasoning-delta', 'text': text},
    },
  });

  void textChunk(String sid, String text) => work.feedFrameForTest({
    'type': 'stream_frame',
    'sessionId': sid,
    'frame': {
      'type': 'chunk',
      'chunk': {'type': 'text-delta', 'text': text},
    },
  });

  void toolEcho(String sid, String callId, int step) => work.feedFrameForTest({
    'type': 'session_event',
    'sessionId': sid,
    'event': {
      'type': 'tool/call',
      'seq': -1,
      'data': {'callId': callId, 'name': 'read', 'arguments': '{}', 'step': step},
    },
  });

  /// 宿主订阅回放(durable 全量快照)。
  void snapshot(String sid, List<Map<String, dynamic>> events) =>
      work.feedFrameForTest({
        'type': 'session_snapshot',
        'sessionId': sid,
        'events': events,
        'kind': 'full',
        'reset': true,
        'done': true,
      });

  Future<void> flushTick() =>
      Future<void>.delayed(const Duration(milliseconds: 90));

  test('重进会话:进行中的任务保留过程块/次级输出,后续 live 增量继续流', () async {
    work.sendSinkForTest = (_) {};
    work.subscribe('S');
    // 会话开始:turn 1 已在流
    ingest(1, 'turn/start', {'turn': 1});
    streamStart('S', 1, 3);
    reasoningChunk('S', '先想一想');
    textChunk('S', '我这就去查');
    await flushTick();
    toolEcho('S', 'c1', 3);

    // 用户退出当前会话
    work.leaveSession();
    expect(work.subscribedId.value, isNull);

    // 重新进入:宿主回放 durable(turn/start 已在 journal 里)
    work.subscribe('S');
    snapshot('S', [event(1, 'turn/start', {'turn': 1})]);

    final g = groupOf('t1');
    expect(
      g.blocks,
      isNotEmpty,
      reason: '重进后主折叠必须有详情可展开(否则只剩「执行中…」空壳)',
    );
    expect(
      g.blocks.map((b) => b.id),
      containsAll(['p3', 's3']),
      reason: '过程块与次级输出块都要恢复',
    );

    // 重进后继续到达的 live 增量:思考链与正文都必须接着流
    reasoningChunk('S', '，再想想');
    await flushTick();
    final p = g.blocks.firstWhere((b) => b.id == 'p3');
    final s = g.blocks.firstWhere((b) => b.id == 's3');
    expect(
      work.blockText(p.liveKey)?.value,
      '先想一想，再想想',
      reason: '重进后思考链增量不能丢',
    );
    expect(
      work.blockText(s.liveKey)?.value,
      '我这就去查',
      reason: '重进后次级输出已流出的正文不能丢',
    );
    textChunk('S', '，继续');
    await flushTick();
    expect(
      work.blockText(s.liveKey)?.value,
      '我这就去查，继续',
      reason: '重进后次级输出增量继续流',
    );
  });

  test('重进会话:任务已结束(durable 定稿)不被修复搞坏', () {
    work.sendSinkForTest = (_) {};
    work.subscribe('S');
    ingest(1, 'turn/start', {'turn': 1});
    ingest(2, 'assistant/message', {
      'turn': 1,
      'step': 3,
      'message': {
        'role': 'assistant',
        'content': [
          {'type': 'reasoning', 'text': '想完了'},
          {'type': 'text', 'text': '过程叙述'},
          {'type': 'tool-call', 'callId': 'c1', 'name': 'read'},
        ],
      },
    });
    ingest(3, 'assistant/message', {
      'turn': 1,
      'step': 5,
      'message': {
        'role': 'assistant',
        'content': [
          {'type': 'text', 'text': '答案正文'},
        ],
      },
    });
    ingest(4, 'turn/end', {
      'turn': 1,
      'reason': {'kind': 'completed'},
    });

    work.leaveSession();
    work.subscribe('S');
    snapshot('S', [
      event(1, 'turn/start', {'turn': 1}),
      event(2, 'assistant/message', {
        'turn': 1,
        'step': 3,
        'message': {
          'role': 'assistant',
          'content': [
            {'type': 'reasoning', 'text': '想完了'},
            {'type': 'text', 'text': '过程叙述'},
            {'type': 'tool-call', 'callId': 'c1', 'name': 'read'},
          ],
        },
      }),
      event(3, 'assistant/message', {
        'turn': 1,
        'step': 5,
        'message': {
          'role': 'assistant',
          'content': [
            {'type': 'text', 'text': '答案正文'},
          ],
        },
      }),
      event(4, 'turn/end', {
        'turn': 1,
        'reason': {'kind': 'completed'},
      }),
    ]);

    final g = groupOf('t1');
    expect(g.endReason, 'completed');
    expect(g.blocks.map((b) => b.id), ['p3', 's3']);
    expect(g.blocks[0].rows.map((r) => r.kind), ['reasoning']);
    expect(g.blocks[1].rows.single.text, '过程叙述');
  });

  test('切到别的会话再切回:进行中的任务照样恢复', () async {
    work.sendSinkForTest = (_) {};
    work.subscribe('A');
    ingest(1, 'turn/start', {'turn': 1});
    streamStart('A', 1, 3);
    reasoningChunk('A', 'A 的思考');
    await flushTick();

    // 切到 B
    work.subscribe('B');
    // 再切回 A(宿主回放 durable turn/start)
    work.subscribe('A');
    snapshot('A', [event(1, 'turn/start', {'turn': 1})]);

    final g = groupOf('t1');
    expect(g.blocks, isNotEmpty, reason: '切回后主折叠必须有详情');
    final p = g.blocks.firstWhere((b) => b.id == 'p3');
    expect(
      work.blockText(p.liveKey)?.value,
      'A 的思考',
      reason: '切回后本会话的 live 段仍在',
    );
  });
}
