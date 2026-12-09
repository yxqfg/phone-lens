// A4/A5 输出分层 UI 单测:
// - 块顺序:按 step 交替「思考与工具 Ⅰ」「次级输出 Ⅰ」「思考与工具 Ⅱ」…;
// - 过程块(思考链 + 工具调用,可折叠)默认收起;
// - 次级输出段**不可折叠**:没有展开态、没有折叠头,主折叠展开即直接可见,
//   自身带内嵌滚动窗口;setBlockExpanded / isBlockExpanded 对 `s*` 一律 no-op;
// - 展开后内容进内嵌滚动窗口(primary:false),内层滚动不影响外层主列表;
// - 主折叠收起 → 所有**过程块**展开态自动重置为收起(次级输出无展开态,不涉及);
// - A3:块内文本走 ValueListenableBuilder,流式增量不重建整列表。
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

  void ingest(int seq, String type, Map<String, dynamic> data) => work
      .debugIngestEventForTest({'type': type, 'seq': seq, 'time': 1700000000000 + seq, 'data': data});

  Map<String, dynamic> noteWithToolCall(int step, String text) => {
        'step': step,
        'message': {
          'content': [
            {'type': 'text', 'text': text},
            {'type': 'tool-call'}, // 过程叙述:turn/end 时留在组内
          ]
        },
      };

  /// 两个 step、每 step 一条过程叙述 + 一个工具调用 → p1/s1/p2/s2。
  void injectTwoSteps() {
    ingest(1, 'turn/start', {'turn': 1});
    ingest(2, 'assistant/message', noteWithToolCall(1, '步骤一过程叙述'));
    ingest(3, 'tool/call', {'callId': 'c1', 'name': 'read', 'step': 1, 'arguments': '{"path":"a"}'});
    ingest(4, 'tool/result', {
      'callId': 'c1',
      'step': 1,
      'message': {
        'content': [
          {'type': 'text', 'text': 'read 完成'}
        ]
      }
    });
    ingest(5, 'assistant/message', noteWithToolCall(2, '步骤二过程叙述'));
    ingest(6, 'tool/call', {'callId': 'c2', 'name': 'grep', 'step': 2, 'arguments': '{"pattern":"x"}'});
    ingest(7, 'tool/result', {
      'callId': 'c2',
      'step': 2,
      'message': {
        'content': [
          {'type': 'text', 'text': 'grep 完成'}
        ]
      }
    });
    // 纯文本答案(无 tool-call → turn/end 时提升出组,不留次级块)
    ingest(8, 'assistant/message', {
      'message': {
        'content': [
          {'type': 'text', 'text': '最终答案'}
        ]
      },
    });
    ingest(9, 'turn/end', {'turn': 1, 'reason': {'kind': 'completed'}});
  }

  Future<void> pumpWork(WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final store = LensStore(await SharedPreferences.getInstance());
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (c) => MediaQuery(
          data: MediaQuery.of(c).copyWith(disableAnimations: true),
          child: WorkScreen(store: store),
        ),
      ),
    ));
    work.subscribe('S');
    await tester.pump();
    injectTwoSteps();
    await tester.pumpAndSettle();
  }

  Finder turnWrap() => find.byWidgetPredicate((w) => w.runtimeType.toString() == '_TurnGroupRow');
  Finder blockTile() => find.byWidgetPredicate((w) => w.runtimeType.toString() == '_WorkBlockTile');

  Future<void> expandGroup(WidgetTester tester) async {
    final r = tester.getRect(turnWrap());
    await tester.tapAt(Offset(r.left + r.width / 2, r.top + 15));
    await tester.pumpAndSettle();
  }

  Future<void> tapBlock(WidgetTester tester, String title) async {
    await tester.tap(find.text(title));
    await tester.pumpAndSettle();
  }

  testWidgets('A4-1 块顺序:按 step 交替过程块/次级输出块', (tester) async {
    await pumpWork(tester);
    await expandGroup(tester);

    for (final r in work.items.value) {
      if (r.kind == 'turnGroup') {
      }
    }
    expect(blockTile(), findsNWidgets(4), reason: '2 个 step × (过程 + 次级输出)');
    final titles = <String>[
      '思考与工具 · 步骤 1',
      '次级输出 · 步骤 1',
      '思考与工具 · 步骤 2',
      '次级输出 · 步骤 2',
    ];
    double prevY = -1;
    for (final t in titles) {
      final f = find.text(t);
      expect(f, findsOneWidget, reason: '块标题 $t');
      final y = tester.getTopLeft(f).dy;
      expect(y, greaterThan(prevY), reason: '$t 必须按 step 交替顺序排列');
      prevY = y;
    }
  });

  testWidgets('A4/A5-2 过程块默认收起;次级输出不可折叠、直接可见', (tester) async {
    await pumpWork(tester);
    await expandGroup(tester);

    // 过程块(思考链 + 工具调用)默认收起:工具行不可见。
    expect(find.text('read'), findsNothing, reason: '过程块默认收起,工具行不可见');
    expect(find.text('grep'), findsNothing, reason: '过程块默认收起,工具行不可见');
    expect(find.text('read 完成'), findsNothing, reason: '过程块默认收起,工具结果不可见');
    expect(find.text('grep 完成'), findsNothing, reason: '过程块默认收起,工具结果不可见');

    // 次级输出**不可折叠**:主折叠一展开就直接可见,不需要(也不能)点开。
    expect(find.text('步骤一过程叙述'), findsOneWidget,
        reason: '次级输出段不可折叠,主折叠展开后直接可见');
    expect(find.text('步骤二过程叙述'), findsOneWidget,
        reason: '次级输出段不可折叠,主折叠展开后直接可见');

    // 次级输出段没有折叠头(无箭头),过程块才有。
    final arrow = find.byIcon(Icons.keyboard_arrow_down);
    expect(
      find.descendant(of: blockTile(), matching: arrow),
      findsNWidgets(2),
      reason: '只有 2 个过程块有折叠箭头;2 个次级输出段没有折叠头',
    );

    // 过程块展开后工具行才出现(验证默认收起可被打破)。
    await tapBlock(tester, '思考与工具 · 步骤 1');
    expect(find.text('read'), findsWidgets, reason: '展开过程块后工具行可见');
  });

  testWidgets('A5-3 展开块进入内嵌滚动窗口:内层滚动不改外层主列表,也不亮定位条', (tester) async {
    await pumpWork(tester);
    await expandGroup(tester);

    // 展开过程块(含工具行)
    await tapBlock(tester, '思考与工具 · 步骤 1');
    expect(find.text('read'), findsWidgets, reason: '过程块展开后工具行可见');

    final inner = find.byWidgetPredicate(
      (w) => w is SingleChildScrollView && w.primary == false,
    );
    expect(inner, findsWidgets, reason: '展开块必须有内嵌滚动窗口(primary:false)');

    // 新语义:次级输出段恒展开 → 未经任何 tap 就必须自带内嵌滚动窗口。
    final secondaryTile = find.ancestor(
      of: find.text('次级输出 · 步骤 1'),
      matching: blockTile(),
    );
    expect(secondaryTile, findsOneWidget, reason: '次级输出段 tile 存在');
    expect(
      find.descendant(of: secondaryTile, matching: inner),
      findsOneWidget,
      reason: '次级输出段不可折叠,默认即带内嵌滑动窗口',
    );
    expect(
      find.descendant(
        of: secondaryTile,
        matching: find.byWidgetPredicate((w) => w is InkWell && w.onTap == null),
      ),
      findsOneWidget,
      reason: '次级输出段块头不可点击(无展开态可切)',
    );
    final outerScrollable = tester.state<ScrollableState>(
      find.descendant(of: find.byType(ListView), matching: find.byType(Scrollable)).first,
    );
    final px0 = outerScrollable.position.pixels;
    // 在内层窗口里滑动:外层主列表不得被拖动
    await tester.drag(inner.first, const Offset(0, -60));
    await tester.pumpAndSettle();
    expect(outerScrollable.position.pixels, px0,
        reason: 'A5:内层滚动不影响外层主列表');
    expect(
      find.byWidgetPredicate((w) => w.runtimeType.toString() == '_WorkRailColumn'),
      findsNothing,
      reason: 'depth>0 的内层滚动通知不得点亮定位条',
    );
  });

  testWidgets('A5-4 主折叠收起 → 所有过程块自动重置为收起', (tester) async {
    await pumpWork(tester);
    await expandGroup(tester);

    // 前置:两个过程块都展开(次级输出本来就没有展开态,不参与重置)。
    await tapBlock(tester, '思考与工具 · 步骤 1');
    await tapBlock(tester, '思考与工具 · 步骤 2');
    expect(find.text('read'), findsWidgets, reason: '前置:过程块 1 已展开');
    expect(find.text('grep'), findsWidgets, reason: '前置:过程块 2 已展开');

    // 收起主折叠(group store 收起时清过程块展开态)
    await expandGroup(tester);
    expect(blockTile(), findsNothing, reason: '主折叠已收起');
    expect(find.text('步骤一过程叙述'), findsNothing,
        reason: '主折叠收起时次级输出段随主折叠整体隐藏');

    // 再展开主折叠:过程块必须回到默认收起
    await expandGroup(tester);
    expect(find.text('read'), findsNothing,
        reason: 'A5:主折叠收起时过程块展开态自动重置为收起');
    expect(find.text('grep'), findsNothing,
        reason: 'A5:主折叠收起时过程块展开态自动重置为收起');
    // 次级输出段依然直接可见(它根本没有展开态,谈不到"重置")
    expect(find.text('步骤一过程叙述'), findsOneWidget,
        reason: '次级输出段不可折叠,主折叠再展开即直接可见');
  });

  testWidgets('A5-5 次级输出段无展开态:setBlockExpanded / isBlockExpanded 对 s* 是 no-op',
      (tester) async {
    await pumpWork(tester);
    await expandGroup(tester);

    final group = work.items.value
        .firstWhere((r) => r.kind == 'turnGroup')
        .group!;
    final secondary = group.segments.whereType<WorkSecondaryOutput>().toList();
    final process = group.segments.whereType<WorkProcessBlock>().toList();
    expect(secondary, isNotEmpty, reason: '前置:存在次级输出段');
    expect(process, isNotEmpty, reason: '前置:存在过程块');

    for (final s in secondary) {
      expect(s.id.startsWith('s'), isTrue, reason: '次级输出段 id 用 s 前缀');
      expect(work.isBlockExpanded(group.key, s.id), isFalse,
          reason: '次级输出段永远没有展开态');
      work.setBlockExpanded(group.key, s.id, true);
      expect(work.isBlockExpanded(group.key, s.id), isFalse,
          reason: 'setBlockExpanded 对次级输出段必须是 no-op');
      expect(find.text('步骤一过程叙述'), findsOneWidget,
          reason: '写入展开态不得改变次级输出的可见性(恒可见)');
      expect(find.text('步骤二过程叙述'), findsOneWidget,
          reason: '写入展开态不得改变次级输出的可见性(恒可见)');
    }

    // 对照:过程块 id 用 p 前缀,展开态可写可读。
    for (final p in process) {
      expect(p.id.startsWith('p'), isTrue, reason: '过程块 id 用 p 前缀');
      expect(work.isBlockExpanded(group.key, p.id), isFalse, reason: '过程块默认收起');
      work.setBlockExpanded(group.key, p.id, true);
      expect(work.isBlockExpanded(group.key, p.id), isTrue, reason: '过程块展开态可写');
    }
    await tester.pumpAndSettle();
  });

  testWidgets('A3-5 流式思考增量不重建整列表(仅 VLB 局部刷新)', (tester) async {
    await pumpWork(tester);
    final state = tester.state<State>(
      find.byWidgetPredicate((w) => w.runtimeType.toString() == '_ChatView'),
    );
    final builds0 = (state as dynamic).debugListBuildsForTest() as int;
    work.streamingReasoning.value = '思考中…';
    await tester.pump();
    expect((state as dynamic).debugListBuildsForTest(), builds0,
        reason: 'A3:streamingReasoning 增量不得 setState 整列表(_ThinkingHint 走 VLB)');
  });
}
