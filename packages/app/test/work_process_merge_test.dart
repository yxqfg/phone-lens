// 需求:相邻过程块合并成一个可折叠块(次级输出是分隔符,不参与合并)。
//
// 断言口径:
// · `p1 s1 p2 p3 … p12 s13` → `p1` / `s1` / 合并块(步骤 2-12)/ `s13`;
// · 严格交替(`p1 s1 p2 s2 p3 s3`)没有相邻过程块 → 保持原样,不合并;
// · 合并块 id 始终是组内第一个 step(`p<首个 step>`),流式过程中追加 step
//   不改变 id,展开态键稳定;
// · 合并块按 parts 逐 step 保留 rows 与 live 源:多个 step 的思考链可以同时
//   流式,展开后全部内容(思考链 + 工具行)按 step 升序可见;
// · 高度预排/渲染都按「一个合并块」计算(块头只出现一次)。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lens_mate/core/api.dart' show LensStore;
import 'package:lens_mate/features/work/work_screen.dart';
import 'package:lens_mate/features/work/work_store.dart';

void main() {
  final work = WorkStore.instance;

  tearDown(() {
    work.sendSinkForTest = null;
    work.detach();
  });

  // ── helpers ─────────────────────────────────────────────────────────────

  void ingest(int seq, String type, Map<String, dynamic> data) => work
      .debugIngestEventForTest({
        'type': type,
        'seq': seq,
        'time': 1700000000000 + seq,
        'data': data,
      });

  void turnStart(int seq, int turn) =>
      ingest(seq, 'turn/start', {'turn': turn});

  void turnEnd(int seq, int turn) => ingest(seq, 'turn/end', {
    'turn': turn,
    'reason': {'kind': 'completed'},
  });

  /// 过程叙述(带 tool-call → turn/end 时留在组内成次级输出)。
  Map<String, dynamic> narration(int step, String text, {String? reasoning}) => {
    'turn': 1,
    'step': step,
    'message': {
      'role': 'assistant',
      'content': [
        if (reasoning != null) {'type': 'reasoning', 'text': reasoning},
        if (text.isNotEmpty) {'type': 'text', 'text': text},
        {'type': 'tool-call', 'callId': 'c$step', 'name': 'read'},
      ],
    },
  };

  void toolCall(int seq, String callId, int step, String path) =>
      ingest(seq, 'tool/call', {
        'callId': callId,
        'name': 'read',
        'arguments': '{"path":"$path"}',
        'step': step,
        'turn': 1,
      });

  void toolResult(int seq, String callId, int step, String text) =>
      ingest(seq, 'tool/result', {
        'callId': callId,
        'step': step,
        'turn': 1,
        'message': {
          'content': [
            {'type': 'text', 'text': text},
          ],
        },
      });

  /// 真正的回答正文(无 tool-call):turn/end 时提升出组。存在它,带 tool-call
  /// 的过程叙述才不会被兜底规则(「最后一条非空 note」)当成答案提走。
  void answer(int seq, String text) => ingest(seq, 'assistant/message', {
    'turn': 1,
    'step': 99,
    'message': {
      'role': 'assistant',
      'content': [
        {'type': 'text', 'text': text},
      ],
    },
  });

  List<WorkTurnGroup> groups() => [
    for (final r in work.items.value)
      if (r.kind == 'turnGroup' && r.group != null) r.group!,
  ];

  WorkTurnGroup groupOf(String key) =>
      groups().firstWhere((g) => g.key == key);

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

  /// 等 50ms flush 定时器真的跑一拍(plain test 用真实时间)。
  Future<void> flushTick() =>
      Future<void>.delayed(const Duration(milliseconds: 90));

  // ── store 层:合并规则 ──────────────────────────────────────────────────

  test('① 相邻过程块合并:次级输出是分隔符,不参与合并', () {
    work.sendSinkForTest = (_) {};
    work.subscribe('S');
    turnStart(1, 1);
    // step 1:思考 + 叙述 + 工具 → p1, s1
    ingest(2, 'assistant/message', narration(1, '叙述一', reasoning: '思考一'));
    toolCall(3, 'c1', 1, 'a.txt');
    // step 2..12:只有过程(工具),中间没有次级输出 → 全部并入一个块
    var seq = 4;
    for (var step = 2; step <= 12; step++) {
      toolCall(seq++, 'c$step', step, 'f$step.txt');
    }
    // step 13:只有叙述 → s13(过程块 p2..p12 后没有相邻过程块)
    ingest(seq++, 'assistant/message', narration(13, '叙述十三'));
    answer(seq++, '最终答案');
    turnEnd(seq, 1);

    final g = groupOf('t1');
    expect(
      g.segments.map((b) => b.id),
      ['p1', 's1', 'p2', 's13'],
      reason: 'p2..p12 合并成一个块;次级输出 s1/s13 作为分隔符各自独立',
    );
    expect(
      g.segments.map((b) => b is WorkProcessBlock),
      [true, false, true, false],
    );

    final merged = g.segments[2] as WorkProcessBlock;
    expect(merged.id, 'p2', reason: '合并块 id = 组内第一个 step');
    expect(merged.step, 2);
    expect(
      merged.parts.map((p) => p.step),
      [for (var s = 2; s <= 12; s++) s],
      reason: 'parts 按 step 升序,一个 step 一个 part',
    );
    expect(
      merged.rows.map((r) => r.step),
      [for (var s = 2; s <= 12; s++) s],
      reason: 'rows 是全部 part rows 的按序拼接',
    );
    expect(merged.rows.every((r) => r.kind == 'tool'), isTrue);
    expect(merged.liveKey, isNull, reason: '合并块内没有思考链 → 无 r 键');
  });

  test('② 严格交替 p1 s1 p2 s2 p3 s3:没有相邻过程块,保持原样', () {
    work.sendSinkForTest = (_) {};
    work.subscribe('S');
    turnStart(1, 1);
    var seq = 2;
    for (var step = 1; step <= 3; step++) {
      ingest(
        seq++,
        'assistant/message',
        narration(step, '叙述$step', reasoning: '思考$step'),
      );
      toolCall(seq++, 'c$step', step, 'f$step.txt');
    }
    answer(seq++, '最终答案');
    turnEnd(seq, 1);

    final g = groupOf('t1');
    expect(
      g.segments.map((b) => b.id),
      ['p1', 's1', 'p2', 's2', 'p3', 's3'],
      reason: '每个过程块都被次级输出隔开 → 不合并',
    );
    for (final b in g.segments.whereType<WorkProcessBlock>()) {
      expect(b.parts, hasLength(1), reason: '${b.id} 不应被合并');
      expect(b.id, 'p${b.step}');
    }
  });

  // ── store 层:流式 id 稳定 + 多 live 源 ─────────────────────────────────

  test('④ 流式追加 step:合并块 id 稳定,展开态保留,多 part 各有 live 源', () async {
    work.sendSinkForTest = (_) {};
    work.subscribe('S');
    turnStart(1, 1);
    streamStart('S', 1, 2);
    reasoningChunk('S', '步骤二');
    await flushTick();

    expect(groupOf('t1').segments.map((b) => b.id), ['p2']);
    work.setBlockExpanded('t1', 'p2', true);
    expect(work.isBlockExpanded('t1', 'p2'), isTrue);

    // step 3 的过程块到来 → 与 step 2 合并;id 必须仍是 p2
    streamStart('S', 1, 3);
    reasoningChunk('S', '步骤三');
    await flushTick();

    final g = groupOf('t1');
    expect(
      g.segments.map((b) => b.id),
      ['p2'],
      reason: '流式合并后 id 仍是组内第一个 step,不能变成 p2-3/p2,3',
    );
    final merged = g.segments.single as WorkProcessBlock;
    expect(merged.step, 2);
    expect(merged.parts.map((p) => p.step), [2, 3]);
    expect(
      merged.parts.map((p) => p.liveKey),
      ['S:turn:1:r:2', 'S:turn:1:r:3'],
      reason: '每个 part 保留自己的 live 键(多个 step 可同时流式)',
    );
    expect(work.blockText('S:turn:1:r:2')?.value, '步骤二');
    expect(work.blockText('S:turn:1:r:3')?.value, '步骤三');
    expect(
      work.isBlockExpanded('t1', 'p2'),
      isTrue,
      reason: 'id 不变 → 展开态键稳定,用户展开的块不会突然收起',
    );
    expect(
      merged.rows.map((r) => r.text),
      containsAll(['步骤二', '步骤三']),
      reason: '合并块 rows = 全部 part 的 rows',
    );
  });

  // ── UI 层:合并块展开看到全部内容 ───────────────────────────────────────

  Future<void> pumpWork(WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final store = LensStore(await SharedPreferences.getInstance());
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (c) => MediaQuery(
            data: MediaQuery.of(c).copyWith(disableAnimations: true),
            child: WorkScreen(store: store),
          ),
        ),
      ),
    );
    work.subscribe('S');
    await tester.pump();
  }

  Finder turnWrap() => find.byWidgetPredicate(
    (w) => w.runtimeType.toString() == '_TurnGroupRow',
  );
  Finder blockTile() => find.byWidgetPredicate(
    (w) => w.runtimeType.toString() == '_WorkBlockTile',
  );

  Future<void> expandGroup(WidgetTester tester) async {
    final r = tester.getRect(turnWrap());
    await tester.tapAt(Offset(r.left + r.width / 2, r.top + 15));
    await tester.pumpAndSettle();
  }

  testWidgets('③ 合并块展开:全部 step 的思考链与工具行都可见', (tester) async {
    await pumpWork(tester);
    // step 1..4 都只有过程(reasoning + tool),中间没有次级输出 → 一个合并块
    ingest(1, 'turn/start', {'turn': 1});
    var seq = 2;
    for (var step = 1; step <= 4; step++) {
      ingest(seq++, 'assistant/message', {
        'turn': 1,
        'step': step,
        'message': {
          'role': 'assistant',
          'content': [
            {'type': 'reasoning', 'text': '思考$step'},
            {'type': 'tool-call', 'callId': 'c$step', 'name': 'read'},
          ],
        },
      });
      toolCall(seq++, 'c$step', step, 'file$step.txt');
      toolResult(seq++, 'c$step', step, '结果$step');
    }
    turnEnd(seq, 1);
    await tester.pumpAndSettle();

    await expandGroup(tester);
    expect(blockTile(), findsOneWidget, reason: '4 个相邻 step 合并成一个块');
    expect(
      find.text('思考与工具 · 步骤 1-4'),
      findsOneWidget,
      reason: '合并块头显示 step 范围',
    );
    expect(find.text('8 项'), findsOneWidget, reason: '项数 = 全部 part rows 之和(4 步 × 思考+工具)');

    // 默认收起:内容不可见
    expect(find.text('思考1'), findsNothing);
    expect(find.text('file1.txt'), findsNothing);

    await tester.tap(find.text('思考与工具 · 步骤 1-4'));
    await tester.pumpAndSettle();

    // 展开后全部 step 的思考链 + 工具行都在(按 step 升序)
    for (var step = 1; step <= 4; step++) {
      expect(find.text('思考$step'), findsOneWidget, reason: '步骤 $step 的思考链');
      expect(find.text('file$step.txt'), findsOneWidget, reason: '步骤 $step 的工具行');
    }
    final y1 = tester.getTopLeft(find.text('思考1')).dy;
    final y4 = tester.getTopLeft(find.text('思考4')).dy;
    expect(y4, greaterThan(y1), reason: '内容按 step 升序排列');
  });

  testWidgets('⑤ 合并块内多个 part 同时流式:两段思考链同时可见且增量置底', (tester) async {
    await pumpWork(tester);
    ingest(1, 'turn/start', {'turn': 1});
    streamStart('S', 1, 2);
    reasoningChunk('S', '步骤二思考\n' * 60);
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump();
    streamStart('S', 1, 3);
    reasoningChunk('S', '步骤三思考\n' * 60);
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump();
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }

    await expandGroup(tester);
    expect(blockTile(), findsOneWidget, reason: '两个 step 合并成一个块');
    expect(find.text('思考与工具 · 步骤 2-3'), findsOneWidget);

    await tester.tap(find.text('思考与工具 · 步骤 2-3'));
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }

    // 两个 part 的 live 文本同时渲染(各自一个 VLB)。需求4返修:底部过程
    // 预览框会同步显示同一段思考尾部,断言须限定在折叠块内(排除预览框)。
    expect(
      find.descendant(of: blockTile(), matching: find.textContaining('步骤二思考')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: blockTile(), matching: find.textContaining('步骤三思考')),
      findsOneWidget,
    );

    final inner = tester.state<ScrollableState>(
      find
          .descendant(
            of: find.byType(SingleChildScrollView),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    expect(
      inner.position.pixels,
      closeTo(inner.position.maxScrollExtent, 1.0),
      reason: '展开瞬间默认置底',
    );
    expect(
      inner.position.maxScrollExtent,
      greaterThan(50.0),
      reason: '前置:合并内容确实超出封顶窗口',
    );

    // 两个 part 同时增长:增量回调都要能触发置底
    final n2 = work.blockText('S:turn:1:r:2')! as ValueNotifier<String>;
    final n3 = work.blockText('S:turn:1:r:3')! as ValueNotifier<String>;
    n2.value += '\n追加二';
    n3.value += '\n追加三';
    await tester.pump();
    await tester.pump();

    expect(find.textContaining('追加二'), findsOneWidget);
    expect(find.textContaining('追加三'), findsOneWidget);
    expect(
      inner.position.pixels,
      closeTo(inner.position.maxScrollExtent, 1.0),
      reason: '多个 part 同时流式时任一增长都要把内层窗口拉回底部',
    );
  });
}

