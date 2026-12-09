// 需求4返修(store 层):过程输出常驻预览 processTail。
//
// 语义:
// · 思考 delta / live tool/call 摘要行 / tool-call 之后的次级输出文本追加进
//   processTail(尾部窗口,≤1200 UTF-16 code units,代理对不截半);
// · 正文(主输出)开始流式 → 清空(关框);同 turn 多 step 不清空;
//   turn 变化 / 回合定稿(session_state running:false)/ stream abandoned 清空;
// · durable 历史(seq>=0)绝不进框——只有 live 过程输出进。
import 'package:flutter_test/flutter_test.dart';

import 'package:lens_mate/features/work/work_store.dart';

void main() {
  final work = WorkStore.instance;

  tearDown(() {
    work.sendSinkForTest = null;
    work.streamingText.value = '';
    work.processTail.value = '';
    work.agentRunning.value = false;
    work.detach();
  });

  void subscribe() => work.subscribe('S');

  void stream(Map<String, dynamic> frame) => work.feedFrameForTest({
        'type': 'stream_frame',
        'sessionId': 'S',
        'frame': frame,
      });

  void start(int turn, int step) =>
      stream({'type': 'start', 'turn': turn, 'step': step});

  void textChunk(String text) => stream({'type': 'chunk', 'chunk': text});

  void reasoningChunk(String text) => stream({
        'type': 'chunk',
        'chunk': {'type': 'reasoning-delta', 'text': text},
      });

  void end() => stream({'type': 'end'});

  /// 让 50ms flush 定时器到期(store 的 chunk 缓冲 → processTail)。
  Future<void> flushTick() =>
      Future<void>.delayed(const Duration(milliseconds: 60));

  void toolEcho(String name, String argsJson, {int turn = 1, int step = 1}) =>
      work.debugIngestEventForTest({
        'type': 'tool/call',
        'data': {
          'callId': 'c-$name',
          'name': name,
          'arguments': argsJson,
          'turn': turn,
          'step': step,
        },
      });

  test('思考 delta → processTail 追加', () async {
    subscribe();
    start(1, 1);
    reasoningChunk('想第一步');
    reasoningChunk('，再想第二步');
    await flushTick();
    expect(work.processTail.value, contains('想第一步'));
    expect(work.processTail.value, contains('，再想第二步'));
    expect(work.streamingText.value, isEmpty, reason: '思考不进主输出正文');
  });

  test('正文开始流式 → 清空 processTail(关框),正文进 streamingText', () async {
    subscribe();
    start(1, 1);
    reasoningChunk('先思考');
    await flushTick();
    expect(work.processTail.value, contains('先思考'));

    textChunk('开始回答');
    await flushTick();
    expect(work.processTail.value, isEmpty, reason: '正文开始 = 过程预览清空');
    expect(work.streamingText.value, contains('开始回答'));

    // 正文开始后的思考 delta 不再进框(框已关)。
    reasoningChunk('正文后的补充思考');
    await flushTick();
    expect(work.processTail.value, isEmpty);
  });

  test('live tool/call 回声 → 追加工具摘要行(含参数细节)', () async {
    subscribe();
    start(1, 1);
    reasoningChunk('准备读文件');
    await flushTick();

    toolEcho('read', '{"path":"lib/main.dart"}');
    expect(work.processTail.value, contains('→ read · lib/main.dart'));

    // 第二次工具调用追加新行(不覆盖)。
    toolEcho('grep', '{"pattern":"TODO"}');
    expect(work.processTail.value, contains('→ grep · TODO'));
  });

  test('工具调用后的文本 → 进 processTail,不进 streamingText', () async {
    subscribe();
    start(1, 1);
    textChunk('工具前的正文');
    await flushTick();
    expect(work.streamingText.value, contains('工具前的正文'));

    toolEcho('read', '{"path":"a.dart"}');
    expect(work.streamingText.value, isEmpty, reason: '正文搬进次级输出块');
    expect(work.processTail.value, contains('工具前的正文'),
        reason: '被搬走的正文也是过程输出,继续留在框里');

    textChunk('工具后的次级输出');
    await flushTick();
    expect(work.processTail.value, contains('工具后的次级输出'));
    expect(work.streamingText.value, isEmpty, reason: '工具后文本不回主输出');
  });

  test('同 turn 多 step:第二次 start 保留过程预览', () async {
    subscribe();
    start(1, 1);
    reasoningChunk('step1 思考');
    await flushTick();
    expect(work.processTail.value, contains('step1 思考'));

    start(1, 2);
    expect(work.processTail.value, contains('step1 思考'),
        reason: '同 turn 的 step 切换不清空过程预览');
  });

  test('turn 变化 start → 清空过程预览', () async {
    subscribe();
    start(1, 1);
    reasoningChunk('turn1 思考');
    await flushTick();
    expect(work.processTail.value, isNotEmpty);

    start(2, 1);
    expect(work.processTail.value, isEmpty, reason: '新 turn 清空上一 turn 的过程预览');
  });

  test('session_state running:false → 清空过程预览', () async {
    subscribe();
    start(1, 1);
    reasoningChunk('回合中的思考');
    await flushTick();
    expect(work.processTail.value, isNotEmpty);

    work.feedFrameForTest({
      'type': 'session_state',
      'sessionId': 'S',
      'running': false,
      'status': 'completed',
    });
    expect(work.processTail.value, isEmpty, reason: '回合定稿清空过程预览');
  });

  test('stream end(正常)→ 保留过程预览到回合定稿', () async {
    subscribe();
    start(1, 1);
    reasoningChunk('结束前的思考');
    await flushTick();
    end();
    expect(work.processTail.value, contains('结束前的思考'),
        reason: 'end 不清空(常驻到 running:false / tail_done)');
  });

  test('stream end(abandoned)→ 清空过程预览', () async {
    subscribe();
    start(1, 1);
    reasoningChunk('被放弃的思考');
    await flushTick();
    stream({
      'type': 'end',
      'outcome': {'kind': 'abandoned'},
    });
    expect(work.processTail.value, isEmpty, reason: 'abandoned 直接清空');
  });

  test('durable tool/call(seq>=0)不进过程预览', () async {
    subscribe();
    start(1, 1);
    reasoningChunk('历史重放前的思考');
    await flushTick();
    final before = work.processTail.value;

    work.debugIngestEventForTest({
      'type': 'tool/call',
      'seq': 10,
      'time': 1700000000000,
      'data': {
        'callId': 'durable-1',
        'name': 'write',
        'arguments': '{"path":"历史文件"}',
        'turn': 1,
        'step': 1,
      },
    });
    expect(work.processTail.value, before, reason: 'durable 历史绝不进框');
    expect(work.processTail.value, isNot(contains('历史文件')));
  });

  test('超过 1200 截尾;emoji 代理对不截半', () async {
    subscribe();
    start(1, 1);
    reasoningChunk('a' * 1300);
    await flushTick();
    expect(work.processTail.value.length, 1200);
    expect(work.processTail.value, 'a' * 1200, reason: '保留原文连续尾部');

    // 奇数长度前缀 + emoji:朴素按 code unit 截断会落在低代理项上。
    work.processTail.value = '';
    start(2, 1);
    reasoningChunk('b${'🎉' * 600}');
    await flushTick();
    final tail = work.processTail.value;
    expect(tail.length, lessThanOrEqualTo(1200));
    expect(tail.codeUnits.first, isNot(inInclusiveRange(0xDC00, 0xDFFF)),
        reason: '首字符不能是孤立低代理项');
    expect(tail.codeUnits.last, isNot(inInclusiveRange(0xD800, 0xDBFF)),
        reason: '尾字符不能是孤立高代理项');
    expect(tail.runes.toList(), isNotEmpty, reason: 'UTF-16 可正常解码');
    expect(tail.replaceAll('🎉', ''), anyOf('', 'b'),
        reason: '除 emoji 与可能的前缀 b 外没有乱码');
  });
}
