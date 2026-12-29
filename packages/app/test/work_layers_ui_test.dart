// A4/A5 输出分层 UI 单测（1.3.8 修订）:
// - 块顺序:按 step 交替「思考与工具 Ⅰ」「次级输出 Ⅰ」「思考与工具 Ⅱ」…;
// - 过程块与次级输出块**都默认收起**(可折叠);折叠态不构建内容;
// - 次级输出展开后按 Markdown/LaTeX 渲染(_workMarkdown),思考链文字保持纯文本;
// - 展开后内容进内嵌滚动窗口(primary:false),内层滚动不影响外层主列表;
// - 主折叠收起 → 所有块(过程 + 次级输出)展开态复位为收起;
// - A3:块内文本走 ValueListenableBuilder,流式增量不重建整列表。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gpt_markdown/gpt_markdown.dart';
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

  Map<String, dynamic> noteWithToolCall(int step, String text, {String? reasoning}) => {
        'step': step,
        'message': {
          'content': [
            if (reasoning != null) {'type': 'reasoning', 'text': reasoning},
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

  /// 单 step:思考链带 Markdown/LaTeX 标记(应保持纯文本)+ 次级输出带
  /// Markdown/LaTeX(展开后应走 GptMarkdown)+ 工具调用 + 最终答案。
  void injectMarkdownStyles() {
    ingest(1, 'turn/start', {'turn': 1});
    ingest(
      2,
      'assistant/message',
      noteWithToolCall(
        1,
        '**次级加粗** 和 \$x^2\$',
        reasoning: '**思考不该渲染** \$y\$',
      ),
    );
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
    ingest(5, 'assistant/message', {
      'message': {
        'content': [
          {'type': 'text', 'text': '最终答案'}
        ]
      },
    });
    ingest(6, 'turn/end', {'turn': 1, 'reason': {'kind': 'completed'}});
  }

  Future<void> pumpWork(
    WidgetTester tester, {
    void Function()? inject,
  }) async {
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
    (inject ?? injectTwoSteps)();
    await tester.pumpAndSettle();
  }

  Finder turnWrap() => find.byWidgetPredicate((w) => w.runtimeType.toString() == '_TurnGroupRow');
  Finder blockTile() => find.byWidgetPredicate((w) => w.runtimeType.toString() == '_WorkBlockTile');
  Finder innerScroll() => find.byWidgetPredicate(
        (w) => w is SingleChildScrollView && w.primary == false,
      );

  Future<void> expandGroup(WidgetTester tester) async {
    final r = tester.getRect(turnWrap());
    await tester.tapAt(Offset(r.left + r.width / 2, r.top + 15));
    await tester.pumpAndSettle();
  }

  Future<void> tapBlock(WidgetTester tester, String title) async {
    await tester.ensureVisible(find.text(title));
    await tester.pumpAndSettle();
    await tester.tap(find.text(title));
    await tester.pumpAndSettle();
  }

  testWidgets('A4-1 块顺序:按 step 交替过程块/次级输出块', (tester) async {
    await pumpWork(tester);
    await expandGroup(tester);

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

  testWidgets('A4/A5-2 过程块与次级输出块都默认收起、点击后展开', (tester) async {
    await pumpWork(tester);
    await expandGroup(tester);

    // 两类块默认都收起:工具行、次级输出正文都不可见(折叠态不构建内容)。
    expect(find.text('read'), findsNothing, reason: '过程块默认收起,工具行不可见');
    expect(find.text('grep'), findsNothing, reason: '过程块默认收起,工具行不可见');
    expect(find.text('read 完成'), findsNothing, reason: '过程块默认收起,工具结果不可见');
    expect(find.text('grep 完成'), findsNothing, reason: '过程块默认收起,工具结果不可见');
    expect(find.textContaining('步骤一过程叙述'), findsNothing,
        reason: '次级输出块默认收起,折叠态不渲染正文');
    expect(find.textContaining('步骤二过程叙述'), findsNothing,
        reason: '次级输出块默认收起,折叠态不渲染正文');

    // 4 个块都有折叠箭头(过程 2 + 次级输出 2)。
    final arrow = find.byIcon(Icons.keyboard_arrow_down);
    expect(
      find.descendant(of: blockTile(), matching: arrow),
      findsNWidgets(4),
      reason: '过程块与次级输出块都有折叠头',
    );

    // 展开次级输出块 → 正文可见。
    await tapBlock(tester, '次级输出 · 步骤 1');
    expect(find.textContaining('步骤一过程叙述'), findsOneWidget,
        reason: '点击展开次级输出块后正文可见');
    expect(find.textContaining('步骤二过程叙述'), findsNothing,
        reason: '只展开被点击的那一块');

    // 展开过程块 → 工具行可见。
    await tapBlock(tester, '思考与工具 · 步骤 1');
    expect(find.text('read'), findsWidgets, reason: '展开过程块后工具行可见');
  });

  testWidgets('A5-3 展开块进入内嵌滚动窗口:内层滚动不改外层主列表,也不亮定位条', (tester) async {
    await pumpWork(tester);
    await expandGroup(tester);

    // 默认都收起:没有任何内嵌滚动窗口。
    expect(innerScroll(), findsNothing, reason: '折叠态不构建内容窗口');

    // 展开过程块(含工具行)
    await tapBlock(tester, '思考与工具 · 步骤 1');
    expect(find.text('read'), findsWidgets, reason: '过程块展开后工具行可见');
    expect(innerScroll(), findsWidgets, reason: '展开块必须有内嵌滚动窗口(primary:false)');

    // 展开次级输出块:同样进入内嵌滚动窗口,块头可点(有展开态)。
    await tapBlock(tester, '次级输出 · 步骤 1');
    expect(find.textContaining('步骤一过程叙述'), findsOneWidget);
    final secondaryTile = find.ancestor(
      of: find.text('次级输出 · 步骤 1'),
      matching: blockTile(),
    );
    expect(secondaryTile, findsOneWidget, reason: '次级输出段 tile 存在');
    final innerInSecondary = find.descendant(of: secondaryTile, matching: innerScroll());
    expect(innerInSecondary, findsOneWidget,
        reason: '次级输出块展开后带内嵌滑动窗口');

    final outerScrollable = tester.state<ScrollableState>(
      find.descendant(of: find.byType(ListView), matching: find.byType(Scrollable)).first,
    );
    final px0 = outerScrollable.position.pixels;
    // 在内层窗口里滑动:外层主列表不得被拖动
    await tester.drag(innerInSecondary, const Offset(0, -60));
    await tester.pumpAndSettle();
    expect(outerScrollable.position.pixels, px0,
        reason: 'A5:内层滚动不影响外层主列表');
    expect(
      find.byWidgetPredicate((w) => w.runtimeType.toString() == '_WorkRailColumn'),
      findsNothing,
      reason: 'depth>0 的内层滚动通知不得点亮定位条',
    );
  });

  testWidgets('A5-4 主折叠收起 → 所有块(过程 + 次级输出)自动重置为收起', (tester) async {
    await pumpWork(tester);
    await expandGroup(tester);

    // 前置:过程块与次级输出块都展开。
    await tapBlock(tester, '思考与工具 · 步骤 1');
    await tapBlock(tester, '思考与工具 · 步骤 2');
    await tapBlock(tester, '次级输出 · 步骤 1');
    expect(find.text('read'), findsWidgets, reason: '前置:过程块 1 已展开');
    expect(find.text('grep'), findsWidgets, reason: '前置:过程块 2 已展开');
    expect(find.textContaining('步骤一过程叙述'), findsOneWidget, reason: '前置:次级输出 1 已展开');

    // 收起主折叠(group store 收起时清所有块展开态)
    await expandGroup(tester);
    expect(blockTile(), findsNothing, reason: '主折叠已收起');
    expect(find.textContaining('步骤一过程叙述'), findsNothing,
        reason: '主折叠收起时次级输出块随主折叠整体隐藏');

    // 再展开主折叠:所有块必须回到默认收起
    await expandGroup(tester);
    expect(find.text('read'), findsNothing,
        reason: 'A5:主折叠收起时过程块展开态自动重置为收起');
    expect(find.text('grep'), findsNothing,
        reason: 'A5:主折叠收起时过程块展开态自动重置为收起');
    expect(find.textContaining('步骤一过程叙述'), findsNothing,
        reason: 'A5:主折叠收起时次级输出块展开态同样自动重置为收起');
  });

  testWidgets('A5-5 次级输出段同样可折叠:isBlockExpanded / setBlockExpanded 对 s* 生效',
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
          reason: '次级输出段默认收起');
      final expected = s.rows.first.text;
      work.setBlockExpanded(group.key, s.id, true);
      expect(work.isBlockExpanded(group.key, s.id), isTrue,
          reason: 'setBlockExpanded 对次级输出段生效');
      await tester.pumpAndSettle();
      expect(find.textContaining(expected), findsOneWidget,
          reason: '写入展开态后该次级输出内容可见');
      work.setBlockExpanded(group.key, s.id, false);
      await tester.pumpAndSettle();
      expect(find.textContaining(expected), findsNothing,
          reason: '收起后内容不渲染');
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

  testWidgets('次级输出展开用 Markdown/LaTeX 渲染;思考链文字保持纯文本', (tester) async {
    await pumpWork(tester, inject: injectMarkdownStyles);
    await expandGroup(tester);

    final secondaryMd = find.byWidgetPredicate(
      (w) => w is GptMarkdown && w.data.contains('次级加粗'),
    );
    final reasoningMd = find.byWidgetPredicate(
      (w) => w is GptMarkdown && w.data.contains('思考不该渲染'),
    );
    // 折叠态:次级输出 Markdown 未构建(省解析/布局开销)
    expect(secondaryMd, findsNothing, reason: '次级输出折叠时不得构建 GptMarkdown');
    expect(reasoningMd, findsNothing);

    // 展开次级输出 → 走 GptMarkdown,且开启 $...$ LaTeX
    await tapBlock(tester, '次级输出 · 步骤 1');
    expect(secondaryMd, findsOneWidget, reason: '次级输出展开后按 Markdown 渲染');
    final md = tester.widget<GptMarkdown>(secondaryMd);
    expect(md.useDollarSignsForLatex, isTrue, reason: r'次级输出同样解析 $...$ / $$...$$ LaTeX');
    expect(md.data.contains(r'$x^2$'), isTrue);

    // 展开过程块 → 思考链文字仍是纯文本 Text(含字面 ** 标记),不进 GptMarkdown
    await tapBlock(tester, '思考与工具 · 步骤 1');
    expect(find.textContaining('**思考不该渲染**'), findsOneWidget,
        reason: '思考链文字保持纯文本,不解析 Markdown/LaTeX');
    expect(
      find.byWidgetPredicate(
        (w) => w is GptMarkdown && w.data.contains('思考不该渲染'),
      ),
      findsNothing,
      reason: '思考链不得走 GptMarkdown',
    );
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
