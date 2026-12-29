// 需求 A4 问题 2 + 1.3.8 修正:过程块与次级输出是两个类型,但**都可折叠**
// (默认收起、各有展开态)。次级输出是输出的一部分:展开后由 UI 按
// Markdown/LaTeX 渲染,思考链保持纯文本;折叠态不构建内容。
//
// 断言口径:
// · 数据结构上「过程块」与「次级输出」是两个类型;
// · 次级输出仍按 data.step 分段,顺序与过程块交替不变
//   (过程块Ⅰ → 次级输出Ⅰ → 过程块Ⅱ → 次级输出Ⅱ … → 主输出);
// · 次级输出保留自身流式能力;
// · 次级输出有展开态:setBlockExpanded / isBlockExpanded 对 s* 可写可读;
// · 主折叠收起复位所有块(含次级输出)的折叠态;
// · 内容完整、顺序正确(渲染侧的滑动窗口高度由 UI 决定,数据层只保证这三点)。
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

  /// 一个 step 的过程叙述(带 tool-call → 留在组内成次级输出)。
  Map<String, dynamic> narration(int step, String text) => {
    'turn': 1,
    'step': step,
    'message': {
      'role': 'assistant',
      'content': [
        {'type': 'reasoning', 'text': '思考$step'},
        {'type': 'text', 'text': text},
        {'type': 'tool-call', 'callId': 'c$step', 'name': 'read'},
      ],
    },
  };

  /// 真正的回答正文(无 tool-call):turn/end 时被提升出组,过程叙述才留在
  /// 组内成次级输出(否则 closeGroup 的兜底规则会把最后一条 note 当答案)。
  Map<String, dynamic> answer(int seq, String text) => {
    'turn': 1,
    'step': 99,
    'message': {
      'role': 'assistant',
      'content': [
        {'type': 'text', 'text': text},
      ],
    },
  };

  void toolCall(int seq, String callId, int step) => ingest(seq, 'tool/call', {
    'callId': callId,
    'name': 'read',
    'arguments': '{"path":"a.txt"}',
    'step': step,
    'turn': 1,
  });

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

  void textChunk(String sid, String text) => work.feedFrameForTest({
    'type': 'stream_frame',
    'sessionId': sid,
    'frame': {
      'type': 'chunk',
      'chunk': {'type': 'text-delta', 'text': text},
    },
  });

  Future<void> flushTick() =>
      Future<void>.delayed(const Duration(milliseconds: 90));

  test('① 两个类型:过程块可折叠 / 次级输出不可折叠', () {
    work.sendSinkForTest = (_) {};
    work.subscribe('S');
    ingest(1, 'turn/start', {'turn': 1});
    ingest(2, 'assistant/message', narration(1, '步骤一叙述'));
    toolCall(3, 'c1', 1);
    ingest(4, 'assistant/message', answer(4, '最终答案'));
    ingest(5, 'turn/end', {
      'turn': 1,
      'reason': {'kind': 'completed'},
    });

    final g = groupOf('t1');
    expect(g.segments, hasLength(2));
    expect(g.segments[0], isA<WorkProcessBlock>(), reason: '思考+工具 = 过程块');
    expect(g.segments[1], isA<WorkSecondaryOutput>(), reason: '叙述 = 次级输出');
    // 两个类型互不兼容,不能用一个「可折叠块」硬套
    expect(g.segments[0], isNot(isA<WorkSecondaryOutput>()));
    expect(g.segments[1], isNot(isA<WorkProcessBlock>()));
    // 过程块独有 hasReasoning,次级输出独有 synthetic
    expect((g.segments[0] as WorkProcessBlock).hasReasoning, isTrue);
    expect((g.segments[1] as WorkSecondaryOutput).synthetic, isFalse);
  });

  test('② 两个类型都有展开态:过程块与次级输出 s* 都可写可读', () {
    work.sendSinkForTest = (_) {};
    work.subscribe('S');
    expect(
      work.isBlockExpanded('t1', 's1'),
      isFalse,
      reason: '次级输出默认收起',
    );
    work.setBlockExpanded('t1', 's1', true);
    expect(
      work.isBlockExpanded('t1', 's1'),
      isTrue,
      reason: '次级输出可折叠 → setBlockExpanded 写入展开态',
    );
    work.setBlockExpanded('t1', 's1', false);
    expect(work.isBlockExpanded('t1', 's1'), isFalse);
    // 过程块照旧可折叠
    work.setBlockExpanded('t1', 'p1', true);
    expect(work.isBlockExpanded('t1', 'p1'), isTrue);
    // 未知 id 仍忽略
    work.setBlockExpanded('t1', 'x1', true);
    expect(work.isBlockExpanded('t1', 'x1'), isFalse);
  });

  test('③ 交替顺序:过程块Ⅰ → 次级输出Ⅰ → 过程块Ⅱ → 次级输出Ⅱ', () {
    work.sendSinkForTest = (_) {};
    work.subscribe('S');
    ingest(1, 'turn/start', {'turn': 1});
    ingest(2, 'assistant/message', narration(1, '步骤一叙述'));
    toolCall(3, 'c1', 1);
    ingest(4, 'assistant/message', narration(2, '步骤二叙述'));
    toolCall(5, 'c2', 2);
    ingest(6, 'assistant/message', answer(6, '最终答案'));
    ingest(7, 'turn/end', {
      'turn': 1,
      'reason': {'kind': 'completed'},
    });

    final g = groupOf('t1');
    expect(
      g.segments.map((b) => b.id),
      ['p1', 's1', 'p2', 's2'],
      reason: '按 step 升序交替;次级输出与过程块并列,不再各自折叠',
    );
    expect(
      g.segments.map((b) => b is WorkProcessBlock),
      [true, false, true, false],
    );
    // 内容完整 + 顺序正确(内嵌滑动窗口的数据前提)
    final s1 = g.segments[1] as WorkSecondaryOutput;
    final s2 = g.segments[3] as WorkSecondaryOutput;
    expect(s1.rows.single.text, '步骤一叙述');
    expect(s2.rows.single.text, '步骤二叙述');
  });

  test('④ 次级输出保留自身流式能力(不因不再折叠而回退)', () async {
    work.sendSinkForTest = (_) {};
    work.subscribe('S');
    ingest(1, 'turn/start', {'turn': 1});
    streamStart('S', 1, 3);
    // 先流一段正文(此刻还是主输出候选)
    textChunk('S', '先看看');
    await flushTick();
    expect(work.streamingText.value, '先看看');

    // live tool/call:该 step 的正文转为次级输出
    work.feedFrameForTest({
      'type': 'session_event',
      'sessionId': 'S',
      'event': {
        'type': 'tool/call',
        'seq': -1,
        'data': {'callId': 'c1', 'name': 'read', 'arguments': '{}'},
      },
    });
    const key = 'S:turn:1:t:3';
    expect(work.streamingText.value, '', reason: '正文流清空');
    expect(
      work.blockText(key)?.value,
      '先看看',
      reason: '已流出的正文搬进次级输出 notifier(不丢字)',
    );

    // 后续 delta 继续写次级输出:流式能力健在
    textChunk('S', '继续');
    await flushTick();
    expect(
      work.blockText(key)?.value,
      '先看看继续',
      reason: '次级输出仍是独立流式 notifier',
    );

    // 次级输出段挂着 liveKey(渲染侧据此自监听)
    final g = groupOf('t1');
    final s = g.segments.whereType<WorkSecondaryOutput>().single;
    expect(s.liveKey, key);
    expect(s.synthetic, isTrue, reason: 'durable 正文未到');
  });

  test('⑤ 主折叠收起复位所有块(过程块 + 次级输出);内容数据仍在', () {
    work.sendSinkForTest = (_) {};
    work.subscribe('S');
    ingest(1, 'turn/start', {'turn': 1});
    ingest(2, 'assistant/message', narration(1, '步骤一叙述'));
    toolCall(3, 'c1', 1);

    work.setTurnExpanded('t1', true);
    work.setBlockExpanded('t1', 'p1', true);
    work.setBlockExpanded('t1', 's1', true);
    expect(work.isBlockExpanded('t1', 'p1'), isTrue);
    expect(work.isBlockExpanded('t1', 's1'), isTrue);

    // 主折叠收起 → 两块折叠态都复位
    work.setTurnExpanded('t1', false);
    expect(
      work.isBlockExpanded('t1', 'p1'),
      isFalse,
      reason: '主折叠收起 → 过程块自动复位为收起',
    );
    expect(
      work.isBlockExpanded('t1', 's1'),
      isFalse,
      reason: '主折叠收起 → 次级输出块展开态同样复位为收起',
    );
    // 次级输出内容不因主折叠收起而丢失(只是随主折叠整体隐藏)
    final s = groupOf('t1').segments.whereType<WorkSecondaryOutput>().single;
    expect(s.rows.single.text, '步骤一叙述', reason: '数据层内容仍在');
  });
}
