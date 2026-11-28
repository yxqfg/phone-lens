// 定位条贴边侧(R3 rail side)单测:纯函数 + 设置页读写 + 默认左/右侧手势对照
// + 气泡横向防裁切。
//
// 修复对象(诊断 rail 根因):定位条三处几何(命中层 right / _RailPainter 右对齐
// 刻度 / 气泡 right)是物理右侧硬编码,既无默认左侧也无偏好。本批把「侧」抽成
// 纯函数 + LensStore.workRailSide 偏好,设置页可选左/右。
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

  group('R3 贴边侧纯函数', () {
    test('R1 workRailOnLeft:left/未知值 → 左;right → 右(物理屏幕侧)', () {
      expect(workRailOnLeft(LensStore.workRailSideLeft), isTrue);
      expect(workRailOnLeft(LensStore.workRailSideRight), isFalse);
      expect(workRailOnLeft('garbage'), isTrue, reason: '未知值按默认左(与 store 白名单降级同义)');
    });

    test('R2 workRailInsetFor:右保持旧 20 零回归;左 max(32, left+8) 起步', () {
      expect(workRailInsetFor(onLeft: false, systemGestureInsets: EdgeInsets.zero), 20.0,
          reason: '右侧 = 旧实现 right:20 逐字节相同');
      expect(workRailInsetFor(onLeft: false, systemGestureInsets: const EdgeInsets.only(left: 40)), 20.0,
          reason: '右侧不看左手势带');
      expect(workRailInsetFor(onLeft: true, systemGestureInsets: EdgeInsets.zero), 32.0,
          reason: '左侧默认 32 起步(不能把 24 当成"已避让系统手势")');
      expect(workRailInsetFor(onLeft: true, systemGestureInsets: const EdgeInsets.only(left: 20)), 32.0,
          reason: '手势带 20 + 缝 8 = 28 < 32 → 仍取 32');
      expect(workRailInsetFor(onLeft: true, systemGestureInsets: const EdgeInsets.only(left: 28)), 36.0,
          reason: '手势带 28 + 缝 8 = 36 > 32 → 内移');
    });

    test('R3 workRailHitWidthFor / workRailBubbleAnchorFor:左 36+32→76,右 44+20→72', () {
      expect(workRailHitWidthFor(true), 36.0, reason: '左侧收窄 36,少压正文起始列');
      expect(workRailHitWidthFor(false), 44.0, reason: '右侧维持旧 44(零回归)');
      expect(workRailBubbleAnchorFor(32, hitWidth: workRailHitWidthFor(true)), 76.0,
          reason: '左侧锚点 32 + 36 + 8 = 76(与旧左值同)');
      expect(workRailBubbleAnchorFor(20), 72.0, reason: '右侧锚点与旧 right:72 逐字节相同');
      expect(workRailBubbleAnchorFor(36, hitWidth: 36), 80.0);
    });

    test('R4 workRailBubbleMaxWidth:240 上限、随列表宽收敛、下限 80 不为负', () {
      expect(workRailBubbleMaxWidth(320, 76), 232.0);
      expect(workRailBubbleMaxWidth(1200, 76), 240.0, reason: '宽窗仍取 240 上限');
      expect(workRailBubbleMaxWidth(100, 76), 80.0, reason: '窄屏下限 80,绝不返回负宽');
    });
  });

  group('R3 定位条摘要:答案提升后兜 g.answer', () {
    test('notes 空 → g.answer 首条非空文本;answer 也空才退工具行/状态', () {
      final g = WorkTurnGroup(key: 't1', startSeq: 0, turn: 1)..endReason = 'completed';
      g.toolRows.add(WorkItem(key: 's1', kind: 'tool', toolName: 'ask_user_question'));
      final wrap = WorkItem(key: 'w1', kind: 'turnGroup', group: g);
      expect(workRailSummaryFor(wrap), '工具调用：ask_user_question',
          reason: '前置:notes/answer 都空时退首个工具行(旧语义不回退)');
      g.answer.add(WorkItem(key: 'a1', kind: 'assistant', text: '提升后的答案正文\n第二行'));
      expect(workRailSummaryFor(wrap), '提升后的答案正文',
          reason: 'reasoning/答案提升后 g.notes 被清空,定位条气泡必须读 g.answer,否则退化成工具名');
    });
  });

  group('R3 设置页:定位条位置', () {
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
      expect(find.text('左侧 · 压缩前不占刻度'), findsOneWidget,
          reason: '入口摘要反映当前状态(默认左 + 压缩裁剪开),不点进去也看得见');

      await tester.tap(find.text('定位条设置'));
      await tester.pumpAndSettle();
      // 子页内三项齐备
      expect(find.text('定位条位置'), findsOneWidget);
      expect(find.text('显示定位条'), findsOneWidget);
      expect(find.text('压缩前历史不进定位条'), findsOneWidget);
      expect(find.text('左侧(默认)'), findsOneWidget, reason: '默认左(需求默认值)');

      await tester.tap(find.text('定位条位置'));
      await tester.pumpAndSettle();
      expect(find.text('右侧'), findsOneWidget, reason: 'BottomSheet 两个选项');
      await tester.tap(find.text('右侧'));
      await tester.pumpAndSettle();
      expect(store.workRailSide, LensStore.workRailSideRight, reason: '写入走 store 白名单 setter');
      expect(changed, 1, reason: '必须回调 onChanged,否则工作页不重建(设置看起来无效)');
      expect(find.text('右侧'), findsOneWidget, reason: 'trailing 文案同步为右侧');
      expect(find.text('左侧(默认)'), findsNothing);
    });
  });

  group('R3 贴边侧手势(widget)', () {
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

    void injectScrollableContent() {
      // 30 条长消息:窄屏(320)/默认(800×600)/宽窗(1200)都保证
      // maxScrollExtent > epsilon(可滚 → 定位条命中层才挂载)。
      for (var i = 0; i < 30; i++) {
        work.debugIngestEventForTest(userEvent(i, '这是一条比较长的用户消息用来撑出滚动距离 $i ' * 4, 'r$i'));
      }
    }

    Future<void> pumpWork(WidgetTester tester, {String? railSide}) async {
      SharedPreferences.setMockInitialValues(railSide == null ? {} : {'lens.workRailSide': railSide});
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
      injectScrollableContent();
      await tester.pumpAndSettle();
    }

    bool railPainted(WidgetTester tester) => tester
        .widgetList<CustomPaint>(
          find.byWidgetPredicate((w) => w is CustomPaint && w.painter.runtimeType.toString() == '_RailPainter'),
        )
        .isNotEmpty;

    /// 拖动贴边侧命中带并返回「拖动认领瞬间」可见条是否浮出(松手后 440ms
    /// 会延迟隐藏,不能在 settle 后断言)。
    Future<bool> dragRailPaints(WidgetTester tester, double x) async {
      final listRect = tester.getRect(find.byType(ListView));
      final g = await tester.startGesture(Offset(x, listRect.top + 8 + 120));
      await tester.pump();
      await g.moveBy(const Offset(0, 30));
      await tester.pump();
      final painted = railPainted(tester);
      await g.up();
      await tester.pumpAndSettle();
      return painted;
    }

    testWidgets('R5 默认左侧:左缘命中带可认领,右缘不再有隐形条', (tester) async {
      await pumpWork(tester);
      final listRect = tester.getRect(find.byType(ListView));
      expect(railPainted(tester), isFalse);
      expect(await dragRailPaints(tester, listRect.right - 42), isFalse,
          reason: '默认左侧:右缘无命中层(旧右缘行为已随侧别参数化)');
      expect(await dragRailPaints(tester, listRect.left + 42), isTrue,
          reason: '左侧命中层(inset 32 + 36 宽 → [32,68])认领拖动并浮出可见条');
    });

    testWidgets('R6 右侧偏好:右缘命中带恢复旧行为', (tester) async {
      await pumpWork(tester, railSide: LensStore.workRailSideRight);
      final listRect = tester.getRect(find.byType(ListView));
      expect(await dragRailPaints(tester, listRect.left + 42), isFalse, reason: '右侧偏好:左缘无命中层');
      expect(await dragRailPaints(tester, listRect.right - 42), isTrue,
          reason: '右侧偏好 = 旧实现几何(right:20,44 宽)');
    });

    testWidgets('R7 窄屏(320)气泡不越过列表区(单边 Positioned 的硬裁修复)', (tester) async {
      tester.view.physicalSize = const Size(320, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await pumpWork(tester);
      final bubble = find.byWidgetPredicate((w) => w is Text && w.maxLines == 3 && w.overflow == TextOverflow.ellipsis);
      // 气泡在拖动中显示(松手即隐藏):拖动未松手前取样
      final listRect2 = tester.getRect(find.byType(ListView));
      final g = await tester.startGesture(Offset(listRect2.left + 42, listRect2.top + 200));
      await tester.pump();
      await g.moveBy(const Offset(0, 30));
      await tester.pump();
      expect(bubble, findsOneWidget);
      final r = tester.getRect(bubble);
      final lr = tester.getRect(find.byType(ListView));
      expect(r.left, greaterThanOrEqualTo(lr.left - 0.5), reason: '气泡不越过列表区左缘(Stack Clip.hardEdge 不裁)');
      expect(r.right, lessThanOrEqualTo(lr.right + 0.5), reason: '气泡不越过列表区右缘');
      expect(r.width, lessThanOrEqualTo(232.0 - 20.0 + 1.0),
          reason: 'maxWidth 按列表区宽收敛(320 − 76 − 12 = 232;再减水平 padding 20)');
      await g.up();
      await tester.pumpAndSettle();
    });

    testWidgets('R8 宽窗(1200)气泡仍取 240 上限', (tester) async {
      tester.view.physicalSize = const Size(1200, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await pumpWork(tester);
      final bubble = find.byWidgetPredicate((w) => w is Text && w.maxLines == 3 && w.overflow == TextOverflow.ellipsis);
      final listRect = tester.getRect(find.byType(ListView));
      final g = await tester.startGesture(Offset(listRect.left + 42, listRect.top + 200));
      await tester.pump();
      await g.moveBy(const Offset(0, 30));
      await tester.pump();
      expect(bubble, findsOneWidget);
      final r = tester.getRect(bubble);
      expect(r.width, lessThanOrEqualTo(240.0 - 20.0 + 1.0), reason: '宽窗 maxWidth 仍为 240');
      await g.up();
      await tester.pumpAndSettle();
    });

    testWidgets('R9 正文左缘竖滑仍滚动列表(命中带不越界抢滚动;真机验收项)', (tester) async {
      await pumpWork(tester);
      final listRect = tester.getRect(find.byType(ListView));
      final scrollable = tester.state<ScrollableState>(
          find.descendant(of: find.byType(ListView), matching: find.byType(Scrollable)).first);
      // 默认左侧几何:命中带 [listLeft+32, listLeft+68]。正文左缘纯滚动区 =
      // [listLeft, listLeft+32);起点取 26(压正文列、不在命中带内)。
      final textEdgeX = listRect.left + 32 - 6;
      final px0 = scrollable.position.pixels;
      final g = await tester.startGesture(Offset(textEdgeX, listRect.center.dy));
      await tester.pump();
      await g.moveBy(const Offset(0, 120));
      await tester.pump();
      expect(railPainted(tester), isFalse, reason: '正文左缘不在命中带内 → 不激活定位条');
      expect(scrollable.position.pixels, greaterThan(px0),
          reason: '真机验收项:正文左缘区域竖滑必须滚动列表,不得被定位条认领');
      await g.up();
      await tester.pumpAndSettle();
      // 命中带内竖滑被定位条认领:列表不滚动(认领范围清晰,不模糊两义)
      final px1 = scrollable.position.pixels;
      final g2 = await tester.startGesture(Offset(listRect.left + 32 + 6, listRect.center.dy));
      await tester.pump();
      await g2.moveBy(const Offset(0, 120));
      await tester.pump();
      expect(railPainted(tester), isTrue, reason: '命中带内竖滑被定位条认领(可见条浮出)');
      expect(scrollable.position.pixels, px1, reason: '命中带内竖滑不滚动列表(带外才滚动)');
      await g2.up();
      await tester.pumpAndSettle();
    });
  });
}
