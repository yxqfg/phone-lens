// A1 定位条 v2 单测:三钮显隐(2s)、上一轮/下一轮语义(16px)、轮次列表
// (maxLines/ellipsis/跳转)、连点、流式冻结。
//
// 旧刻度条(拖动/气泡/几何)已整体删除,本文件是它行为的替代覆盖:
// - 平时隐藏;用户上下滑动时出现;停止滑动 2 秒后隐藏;
// - 上=上一个回答轮次头,下=下一个回答轮次头,中=轮次列表;
// - `_stepRound` 语义:已滚过当前轮头 >16px 时「上一轮」先回当前轮头,
//   否则去上一轮;「下一轮」= 当前轮 +1;两端 clamp,no-op 不抛。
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

  group('A1 纯函数', () {
    test('workRoundIndexAt:越过头的最近一轮;全在最新端下方时取最新轮;空表 -1', () {
      const targets = [1000.0, 500.0, 0.0]; // 最旧→最新,数值递减
      expect(workRoundIndexAt(targets, 0), 2, reason: '贴底 = 最新轮');
      expect(workRoundIndexAt(targets, 300), 2, reason: '尚未滚过 500 的轮头');
      expect(workRoundIndexAt(targets, 600), 1, reason: '已越过 500,视口顶落在第 1 轮');
      expect(workRoundIndexAt(targets, 1200), 0, reason: '越过最旧轮头 → 最旧轮');
      expect(workRoundIndexAt(const [], 0), -1);
    });

    test('workRoundHeadOffsets 与 estimateJumpPixels 逐项相等(一次前缀和)', () {
      final rounds = [
        const WorkRound(key: 'a', seq: 1, itemIndex: 0, text: ''),
        const WorkRound(key: 'b', seq: 2, itemIndex: 2, text: ''),
        const WorkRound(key: 'c', seq: 3, itemIndex: 4, text: ''),
      ];
      final heights = <double>[50, 60, 70, 80, 90];
      const viewport = 300.0;
      const maxExtent = 1000.0;
      final got = workRoundHeadOffsets(
        rounds: rounds,
        builderHeights: heights,
        itemCount: 5,
        streamingFirst: 0,
        viewportExtent: viewport,
        maxScrollExtent: maxExtent,
      );
      final expected = [
        for (final r in rounds)
          estimateJumpPixels(
            builderHeights: heights,
            targetBuilderIndex: 5 - 1 - r.itemIndex,
            viewportExtent: viewport,
            maxScrollExtent: maxExtent,
          ),
      ];
      expect(got, expected, reason: 'A1:前缀和结果必须与逐轮 estimateJumpPixels 完全一致');
    });

    test('workRounds:每条 user 行一轮;skipCompacted 从压缩标记起算', () {
      final items = [
        WorkItem(key: 'u1', kind: 'user', text: '第一问', seq: 1),
        WorkItem(key: 'a1', kind: 'assistant', text: '答', seq: 2),
        WorkItem(key: 'c1', kind: 'command', text: '/compact', seq: 3, commandName: 'compact'),
        WorkItem(key: 'u2', kind: 'user', text: '第二问', seq: 4),
      ];
      expect(workRounds(items).map((r) => r.key), ['u1', 'u2']);
      expect(workRounds(items, skipCompacted: true).map((r) => r.key), ['u2']);
    });
  });

  group('A1 三钮(widget)', () {
    Map<String, dynamic> userEvent(int seq, String text, String rpcId) => {
          'type': 'user/message',
          'seq': seq,
          'time': 1700000000000 + seq,
          'data': {
            'content': [
              {'type': 'text', 'text': text}
            ],
            'source': {'kind': 'user', 'rpcId': rpcId},
            'role': 'user',
            'id': rpcId,
          },
        };

    void ingest(int seq, String type, Map<String, dynamic> data) => work
        .debugIngestEventForTest({'type': type, 'seq': seq, 'time': 1700000000000 + seq, 'data': data});

    /// 6 轮、每轮长文本,保证 maxScrollExtent 足够大(可滚 → _railCanScroll)。
    void injectRounds() {
      for (var i = 0; i < 6; i++) {
        work.debugIngestEventForTest(
          userEvent(i * 4, '第$i轮用户提问 ' * 12, 'r$i'),
        );
        ingest(i * 4 + 1, 'turn/start', {'turn': i + 1});
        ingest(i * 4 + 2, 'assistant/message', {
          'message': {
            'content': [
              {'type': 'text', 'text': '第$i轮回复正文 ' * 20}
            ]
          },
          'turn': i + 1,
        });
        ingest(i * 4 + 3, 'turn/end', {'turn': i + 1, 'reason': {'kind': 'completed'}});
      }
    }

    Future<LensStore> pumpWork(WidgetTester tester, {Map<String, Object> prefs = const {}}) async {
      SharedPreferences.setMockInitialValues(prefs);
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
      injectRounds();
      await tester.pumpAndSettle();
      return store;
    }

    Finder railColumn() => find.byWidgetPredicate(
        (w) => w.runtimeType.toString() == '_WorkRailColumn');

    /// 2026-12-12:三钮常驻挂载（只切 opacity），用 opacity 表示显隐。
    double railOpacity(WidgetTester tester) {
      final col = railColumn();
      if (col.evaluate().isEmpty) return -1;
      final op =
          find.ancestor(of: col.first, matching: find.byType(Opacity)).first;
      return tester.widget<Opacity>(op).opacity;
    }

    State chatState(WidgetTester tester) =>
        tester.state<State>(find.byWidgetPredicate((w) => w.runtimeType.toString() == '_ChatView'));

    /// 上滑列表(反向列表 +dy = 向更旧内容)→ 用户滚动信号 → 定位条浮出。
    ///
    /// 2026-12-11 全局毛玻璃:列表视口向上延伸 kToolbarHeight(顶栏玻璃),
    /// 同样 120px 上滑在新视口里会看到更旧一轮的轮头;需要「仍停在最新轮」
    /// 前提的用例改传更小的 dy。
    Future<void> scrollToShowRail(WidgetTester tester, {double dy = 120}) async {
      await tester.drag(find.byType(ListView), Offset(0, dy));
      await tester.pump();
    }

    testWidgets('A1-1 平时隐藏;用户滑动出现;停止 2 秒后隐藏', (tester) async {
      await pumpWork(tester);
      expect(railColumn(), findsOneWidget, reason: '常驻挂载，不随显隐卸载');
      expect(railOpacity(tester), 0, reason: 'A1:平时隐藏 = opacity 0');

      await scrollToShowRail(tester);
      expect(railOpacity(tester), 1, reason: '用户上下滑动 → 定位条出现');

      // 未到 2s 仍可见
      await tester.pump(const Duration(milliseconds: 1500));
      expect(railOpacity(tester), 1);
      // 超过 2s → 自动隐藏
      await tester.pump(const Duration(milliseconds: 700));
      expect(railOpacity(tester), 0, reason: '停止滑动超过 2 秒后隐藏');
    });

    testWidgets('A1-2 三颗 36×36 圆钮紧凑一列(总高 132),垂直居中', (tester) async {
      await pumpWork(tester);
      await scrollToShowRail(tester);
      final col = railColumn();
      expect(col, findsOneWidget);
      final size = tester.getSize(col);
      expect(size.width, 36.0, reason: '按钮宽 36');
      expect(size.height, 132.0, reason: '3×36 + 2×12 = 132');
      final listRect = tester.getRect(find.byType(ListView));
      final colRect = tester.getRect(col);
      final expectedTop = listRect.top + (listRect.height - 132.0) / 2;
      expect(colRect.top, closeTo(expectedTop, 1.0),
          reason: '整体垂直居中于列表区(中间 1/3 带内 132dp 一簇)');
    });

    testWidgets('A1-3 贴右侧偏好:按钮列在列表区右侧', (tester) async {
      await pumpWork(tester, prefs: {'lens.workRailSide': LensStore.workRailSideRight});
      await scrollToShowRail(tester);
      final col = railColumn();
      expect(col, findsOneWidget);
      final listRect = tester.getRect(find.byType(ListView));
      final colRect = tester.getRect(col);
      expect(colRect.right, closeTo(listRect.right - 8.0, 1.0),
          reason: '右侧固定 8dp 贴边(左右对称)');
    });

    testWidgets('A1-4 上一轮/下一轮:跳轮次头;两端 clamp 不抛;连点安全', (tester) async {
      await pumpWork(tester);
      final chat = chatState(tester);
      // 初始贴底 = 最新轮(第 5 轮,user i=5 → rounds[5])
      expect((chat as dynamic).debugRoundIndexForTest(), 5);

      // 40px 上滑(视口增高后 120px 会跨到上一轮轮头;40px 仍停在最新轮)。
      await scrollToShowRail(tester, dy: 40);
      final scrollable = tester
          .state<ScrollableState>(find.descendant(of: find.byType(ListView), matching: find.byType(Scrollable)).first);
      final px0 = scrollable.position.pixels;

      // 下一轮:已在最新轮 → no-op(不得跳回最新轮头)
      await tester.tap(find.byIcon(Icons.keyboard_arrow_down));
      await tester.pumpAndSettle();
      expect(scrollable.position.pixels, closeTo(px0, 1.0),
          reason: '「下一轮」在最新轮时 no-op');

      // 上一轮:已滚过当前轮头 40px > 16 → 先回当前轮头(仍是第 5 轮)
      await tester.tap(find.byIcon(Icons.keyboard_arrow_up));
      await tester.pumpAndSettle();
      expect((chat as dynamic).debugRoundIndexForTest(), 5,
          reason: '16px 规则:先回当前轮头');

      // 已在轮头 → 再上一轮 = 第 4 轮
      await tester.tap(find.byIcon(Icons.keyboard_arrow_up));
      await tester.pumpAndSettle();
      expect((chat as dynamic).debugRoundIndexForTest(), 4,
          reason: '「上一轮」= 当前轮 -1');
      expect((chat as dynamic).debugFollowingForTest(), isFalse,
          reason: 'A1/stream:跳到中间轮次 = 浏览意图,流式行冻结');

      // 再上一轮 → 第 3 轮
      await tester.tap(find.byIcon(Icons.keyboard_arrow_up));
      await tester.pumpAndSettle();
      expect((chat as dynamic).debugRoundIndexForTest(), 3);

      // 再下一轮 → 第 4 轮
      await tester.tap(find.byIcon(Icons.keyboard_arrow_down));
      await tester.pumpAndSettle();
      expect((chat as dynamic).debugRoundIndexForTest(), 4,
          reason: '「下一轮」= 当前轮 +1');

      // 连点(不 settle):不得抛异常/不得死锁
      await tester.tap(find.byIcon(Icons.keyboard_arrow_up));
      await tester.tap(find.byIcon(Icons.keyboard_arrow_up));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: 'A1:连点不抛');
    });

    testWidgets('A1-5 轮次列表:聊天同向(旧上→新下)、打开置底、两行省略、当前轮标记、点选跳转', (tester) async {
      await pumpWork(tester);
      final chat = chatState(tester);
      await scrollToShowRail(tester);
      await tester.tap(find.byIcon(Icons.list_alt));
      await tester.pumpAndSettle();

      expect(find.text('选择轮次'), findsOneWidget);
      expect(find.text('共 6 轮'), findsOneWidget);

      final sheet = find.byType(BottomSheet);
      final t5 = find.descendant(of: sheet, matching: find.textContaining('第5轮用户提问'));
      final t0 = find.descendant(of: sheet, matching: find.textContaining('第0轮用户提问'));
      expect(t5, findsOneWidget);
      expect(t0, findsOneWidget);
      expect(tester.getTopLeft(t5).dy, greaterThan(tester.getTopLeft(t0).dy),
          reason: '聊天同向:最新轮(第5轮)在最下面,第一轮在最上面');

      // 打开即置底:reverse 列表的底部端 = offset 0(最新一轮所在端)
      final sheetScroll = find.descendant(
          of: sheet, matching: find.byType(Scrollable)).first;
      final sheetList = tester.widget<ListView>(
          find.descendant(of: sheet, matching: find.byType(ListView)));
      expect(sheetList.reverse, isTrue, reason: 'reverse 从底部起排 → 初始停在最新一轮');
      expect(tester.state<ScrollableState>(sheetScroll).position.pixels, 0.0,
          reason: '打开弹出卡时停在底部(最新端),不回到顶部');

      // 标题最多两行 + 省略号
      final title = tester.widget<Text>(
        find.descendant(of: sheet, matching: find.textContaining('第3轮用户提问')),
      );
      expect(title.maxLines, 2);
      expect(title.overflow, TextOverflow.ellipsis);

      // 点选第 3 轮 → 弹窗关闭并跳转
      await tester.tap(
        find.descendant(of: sheet, matching: find.textContaining('第3轮用户提问')),
      );
      await tester.pumpAndSettle();
      expect(find.text('选择轮次'), findsNothing, reason: '选中后关闭弹窗');
      expect((chat as dynamic).debugRoundIndexForTest(), 3,
          reason: '点选轮次 → 跳到该轮次头');
    });
  });
}
