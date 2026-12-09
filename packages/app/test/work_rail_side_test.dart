// 定位条贴边侧(A1 三钮版)单测:纯函数 + 设置页读写 + 入口摘要文案。
//
// A1 重构:旧「均匀刻度条 + 拖动/气泡」几何整体删除,改为贴同一边垂直一列的
// 三颗 36×36 圆钮。侧别仍由 LensStore.workRailSide 偏好决定(默认右侧),几何
// 只剩 workRailEdgeInset——左右对称固定 8dp 贴边。手势/显隐/轮次列表的 widget
// 行为在 work_rail_v2_test.dart 覆盖。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lens_mate/core/api.dart' show LensStore;
import 'package:lens_mate/features/settings/settings_subpages.dart';
import 'package:lens_mate/features/work/work_screen.dart';
import 'package:lens_mate/features/work/work_store.dart';

void main() {
  final work = WorkStore.instance;

  tearDown(() {
    work.sendSinkForTest = null;
    work.detach();
  });

  group('A1 贴边侧纯函数', () {
    test('R1 workRailOnLeft:left → 左;right/未知值 → 右(物理屏幕侧)', () {
      expect(workRailOnLeft(LensStore.workRailSideLeft), isTrue);
      expect(workRailOnLeft(LensStore.workRailSideRight), isFalse);
      expect(workRailOnLeft('garbage'), isFalse, reason: '未知值按默认右(与 store 白名单降级同义)');
    });

    test('R2 workRailEdgeInset:左右对称固定 8dp(贴边)', () {
      expect(
          workRailEdgeInset(onLeft: false, systemGestureInsets: EdgeInsets.zero), 8.0,
          reason: '右侧固定 8dp 贴边');
      expect(
          workRailEdgeInset(onLeft: false, systemGestureInsets: const EdgeInsets.only(right: 40)), 8.0,
          reason: '手势带不参与内缩计算(定位条是 tap 不是 swipe)');
      expect(
          workRailEdgeInset(onLeft: true, systemGestureInsets: EdgeInsets.zero), 8.0,
          reason: '左侧同样固定 8dp 贴边');
      expect(
          workRailEdgeInset(onLeft: true, systemGestureInsets: const EdgeInsets.only(left: 20)), 8.0,
          reason: '左侧不因手势带内移,否则按钮被推到屏幕中间');
      expect(
          workRailEdgeInset(onLeft: true, systemGestureInsets: const EdgeInsets.only(left: 28)), 8.0,
          reason: '左侧手势带 28 也不内移');
      // 对称性:任意手势带下两侧内缩必须相等
      expect(
          workRailEdgeInset(onLeft: true, systemGestureInsets: const EdgeInsets.symmetric(horizontal: 24)),
          workRailEdgeInset(onLeft: false, systemGestureInsets: const EdgeInsets.symmetric(horizontal: 24)),
          reason: '两侧内缩必须完全相等');
    });
  });

  group('A1 定位条摘要(空轮次回退 turnGroup 文案)', () {
    test('notes 空 → g.answer 首条非空文本;answer 也空才退工具行/状态', () {
      final g = WorkTurnGroup(key: 't1', startSeq: 0, turn: 1)..endReason = 'completed';
      g.toolRows.add(WorkItem(key: 's1', kind: 'tool', toolName: 'ask_user_question'));
      final wrap = WorkItem(key: 'w1', kind: 'turnGroup', group: g);
      expect(workRailSummaryFor(wrap), '工具调用：ask_user_question',
          reason: '前置:notes/answer 都空时退首个工具行(旧语义不回退)');
      g.answer.add(WorkItem(key: 'a1', kind: 'assistant', text: '提升后的答案正文\n第二行'));
      expect(workRailSummaryFor(wrap), '提升后的答案正文',
          reason: 'reasoning/答案提升后 g.notes 被清空,摘要必须读 g.answer,否则退化成工具名');
    });

    test('workRounds 空 user 行时回退 turnGroup 行文案', () {
      final g = WorkTurnGroup(key: 't1', startSeq: 0, turn: 1)..endReason = 'completed';
      g.notes.add(WorkItem(key: 'n1', kind: 'assistant', text: '回退摘要'));
      final items = [
        WorkItem(key: 'w1', kind: 'turnGroup', group: g, seq: 3),
      ];
      final rounds = workRounds(items);
      expect(rounds, hasLength(1));
      expect(rounds.single.key, 'w1');
      expect(rounds.single.seq, 3);
      expect(rounds.single.text, '回退摘要');
    });
  });

  group('A1 设置页:定位条入口摘要与子页', () {
    testWidgets('入口收拢:工作页只留一项,子页内选右后 store 落盘 + onChanged 回调 + 文案同步', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final store = LensStore(await SharedPreferences.getInstance());
      var changed = 0;
      await tester.pumpWidget(MaterialApp(
        home: WorkBetaSettingsPage(store: store, onChanged: () => changed++),
      ));
      // 三条定位条项收拢成一个入口:工作页不再平铺细节项
      expect(find.text('定位条设置'), findsOneWidget);
      expect(find.text('定位条位置'), findsNothing, reason: '已收进子页');
      expect(find.text('显示定位条'), findsNothing, reason: '已收进子页');
      expect(find.text('压缩前历史不进定位条'), findsNothing, reason: '已收进子页');
      expect(find.text('右侧 · 压缩前不进轮次列表'), findsOneWidget,
          reason: '入口摘要反映当前状态(默认右 + 压缩裁剪开)——A1 文案由"刻度"改为"轮次列表"');

      await tester.tap(find.text('定位条设置'));
      await tester.pumpAndSettle();
      // 子页内三项齐备
      expect(find.text('定位条位置'), findsOneWidget);
      expect(find.text('显示定位条'), findsOneWidget);
      expect(find.text('压缩前历史不进定位条'), findsOneWidget);
      expect(find.text('右侧(默认)'), findsOneWidget, reason: '默认右(需求默认值)');

      await tester.tap(find.text('定位条位置'));
      await tester.pumpAndSettle();
      expect(find.text('左侧'), findsOneWidget, reason: 'BottomSheet 两个选项');
      await tester.tap(find.text('左侧'));
      await tester.pumpAndSettle();
      expect(store.workRailSide, LensStore.workRailSideLeft, reason: '写入走 store 白名单 setter');
      expect(changed, 1, reason: '必须回调 onChanged,否则工作页不重建(设置看起来无效)');
      expect(find.text('左侧'), findsOneWidget, reason: 'trailing 文案同步为左侧');
      expect(find.text('右侧(默认)'), findsNothing);
    });
  });
}
