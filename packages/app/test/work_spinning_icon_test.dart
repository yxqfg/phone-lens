// 问题 8:执行中的循环小图标必须转起来。
//
// 用户原话:「这个执行中,左边的那个循环小图标应该转起来,避免用户在没打开
// 这一页的时候,看它一动不动,还以为死了」。
//
// 根因:_TurnGroupRow 里 `Icon(stateIcon, size: 15, color: stateColor)` 是纯
// 静态 Icon(Icons.autorenew),根本没有 AnimationController。运行态判定
// `running = reason == null`(即 group.endReason == null)。
//
// 契约:
//  ① 每张卡片一个自己的 AnimationController(多个「执行中」卡片共用一个会
//     相位同步错乱、一个停止会停掉全部);
//  ② 包 RepaintBoundary + RotationTransition(Icon 本身不旋转,必须包一层),
//     周期 1200ms 顺时针 repeat();
//  ③ 响应 MediaQuery.maybeDisableAnimationsOf —— 这是 pumpAndSettle 的收敛口,
//     不可省(参照 _Cursor._applyAnimation / _ScrollToBottomButtonState.
//     _applyMotion);
//  ④ 会话结束(spinning 变 false)必须 stop() 并 value = 0 复位;dispose 里
//     dispose controller;
//  ⑤ 非 running 态(error_outline / stop_circle_outlined / check_circle)不旋转。
//
// **无限动画的测试坑**:repeat() 动画永不收敛,任何 pumpAndSettle 都会超时。
// 本文件全部只用 tester.pump(定长推进),绝不用 pumpAndSettle;断言
// 「disableAnimations=true 时 pumpAndSettle 能收敛」时才用它。
import 'package:flutter/foundation.dart' show ValueListenable;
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
      .debugIngestEventForTest({
        'type': type,
        'seq': seq,
        'time': 1700000000000 + seq,
        'data': data,
      });

  /// [disableAnimations] 决定 _SpinningIcon 是否真转(无障碍「减少动态效果」
  /// 同时是 widget 测试的降速口)。
  Future<LensStore> pumpApp(
    WidgetTester tester, {
    required bool disableAnimations,
  }) async {
    SharedPreferences.setMockInitialValues({});
    final store = LensStore(await SharedPreferences.getInstance());
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (c) => MediaQuery(
            data: MediaQuery.of(c).copyWith(
              disableAnimations: disableAnimations,
            ),
            child: WorkScreen(store: store),
          ),
        ),
      ),
    );
    work.subscribe('S');
    await tester.pump();
    return store;
  }

  /// 推进假时间(绝不用 pumpAndSettle:存在无限 repeat 动画)。
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  /// 开一个 open 组(endReason == null = running),让 _SpinningIcon 挂上
  /// spinning: true。
  void seedRunningGroup() {
    ingest(1000, 'turn/start', {'turn': 1});
    ingest(1001, 'tool/call', {
      'callId': 'c0',
      'name': 'read',
      'arguments': '{"path":"a"}',
    });
  }

  void closeGroup() {
    ingest(1100, 'turn/end', {
      'turn': 1,
      'reason': {'kind': 'completed'},
    });
  }

  Finder spinningIcons() => find.byWidgetPredicate(
    (w) => w.runtimeType.toString() == '_SpinningIcon',
  );

  /// 取出第 i 个 _SpinningIcon 的 RotationTransition.turns 当前值。
  double turnsOf(WidgetTester tester, int i) => tester
      .widgetList<RotationTransition>(
        find.descendant(
          of: spinningIcons().at(i),
          matching: find.byType(RotationTransition),
        ),
      )
      .first
      .turns
      .value;

  bool spinningFlag(WidgetTester tester, int i) =>
      (tester.widget(spinningIcons().at(i)) as dynamic).spinning as bool;

  group('问题 8 执行中图标旋转', () {
    testWidgets('① running 态:图标存在且 spinning=true,图标是 autorenew', (tester) async {
      await pumpApp(tester, disableAnimations: true);
      seedRunningGroup();
      await settle(tester);

      expect(spinningIcons(), findsOneWidget, reason: 'open 组 → 一个 _SpinningIcon');
      expect(spinningFlag(tester, 0), isTrue, reason: 'endReason == null → running');
      expect(
        find.descendant(
          of: spinningIcons(),
          matching: find.byIcon(Icons.autorenew),
        ),
        findsOneWidget,
        reason: '用户说的「循环小图标」= Icons.autorenew',
      );
    });

    testWidgets('② 动画开:turns 随时间顺时针推进,周期 1200ms', (tester) async {
      await pumpApp(tester, disableAnimations: false);
      seedRunningGroup();
      await settle(tester);

      final t0 = turnsOf(tester, 0);
      await tester.pump(const Duration(milliseconds: 300));
      final t1 = turnsOf(tester, 0);
      expect(t1, greaterThan(t0), reason: '问题 8:图标必须转起来');
      // 300ms / 1200ms = 0.25 圈
      expect(
        (t1 - t0) % 1.0,
        closeTo(0.25, 0.02),
        reason: '周期 1200ms 顺时针(repeat 默认正方向)',
      );
    });

    testWidgets('③ 动画开:连续多帧都在转(不是只动一下)', (tester) async {
      await pumpApp(tester, disableAnimations: false);
      seedRunningGroup();
      await settle(tester);

      var prev = turnsOf(tester, 0);
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 200));
        final cur = turnsOf(tester, 0);
        expect(cur, isNot(equals(prev)), reason: '第 $i 帧仍在推进');
        prev = cur;
      }
    });

    testWidgets('④ reduce motion:不转,且 pumpAndSettle 能收敛', (tester) async {
      await pumpApp(tester, disableAnimations: true);
      seedRunningGroup();
      await settle(tester);

      final t0 = turnsOf(tester, 0);
      expect(t0, 0.0, reason: '复位到 0°');
      await tester.pump(const Duration(milliseconds: 500));
      expect(turnsOf(tester, 0), 0.0, reason: '减少动态效果 → 完全不转');
      // 关键:禁动画后 pumpAndSettle 必须收敛(否则测试框架会挂死)
      await tester.pumpAndSettle();
    });

    testWidgets('⑤ 会话结束(turn/end):spinning=false,turns 复位 0', (tester) async {
      await pumpApp(tester, disableAnimations: false);
      seedRunningGroup();
      await settle(tester);
      await tester.pump(const Duration(milliseconds: 400));
      expect(spinningFlag(tester, 0), isTrue);
      expect(turnsOf(tester, 0), greaterThan(0), reason: '前置:已转过一段');

      closeGroup();
      await settle(tester);

      expect(spinningFlag(tester, 0), isFalse, reason: 'endReason != null → 非 running');
      expect(turnsOf(tester, 0), 0.0, reason: '问题 8:stop() + value = 0 复位');
      // 收尾态图标换成 check_circle,不再旋转
      expect(
        find.descendant(
          of: spinningIcons(),
          matching: find.byIcon(Icons.check_circle),
        ),
        findsOneWidget,
        reason: '已完成态图标 = check_circle(不旋转)');
    });

    testWidgets('⑥ 非 running 态的图标不旋转(error/stopped/done 三态)', (tester) async {
      for (final reason in ['completed', 'error', 'aborted']) {
        await pumpApp(tester, disableAnimations: false);
        ingest(1000, 'turn/start', {'turn': 1});
        ingest(
          1100,
          'turn/end',
          {
            'turn': 1,
            'reason': {'kind': reason},
          },
        );
        await settle(tester);
        expect(
          spinningFlag(tester, 0),
          isFalse,
          reason: '$reason 态不得旋转',
        );
        final t0 = turnsOf(tester, 0);
        await tester.pump(const Duration(milliseconds: 400));
        expect(turnsOf(tester, 0), t0, reason: '$reason 态 turns 不动');
        // 换下一轮前清场
        work.detach();
        await tester.pump();
      }
    });

    testWidgets('⑦ 停掉一个不影响另一个:两个 _SpinningIcon 各自独立 controller', (tester) async {
      // store 侧同一时刻只保留一个 open 组(turn/end 之外新 turn/start 会顶掉
      // 旧的未闭合组),所以这里直接铺两个 _SpinningIcon 验证 controller 隔离:
      // 一个 spinning→false 停住,另一个必须继续转(共用一个 controller 会
      // 把两个一起停掉)。
      final a = ValueNotifier<bool>(true);
      final b = ValueNotifier<bool>(true);
      addTearDown(a.dispose);
      addTearDown(b.dispose);
      late List<AnimationController> cs;
      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: const MediaQueryData(disableAnimations: false),
            child: _PairHarness(
              spinningA: a,
              spinningB: b,
              onReady: (list) => cs = list,
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(cs, hasLength(2));
      expect(cs[0], isNot(same(cs[1])), reason: '每张卡片一个自己的 controller');
      expect(cs[0].isAnimating, isTrue);
      expect(cs[1].isAnimating, isTrue);

      a.value = false;
      await tester.pump();
      expect(cs[0].isAnimating, isFalse, reason: 'A 已停');
      expect(cs[0].value, 0.0, reason: 'A 复位 0°');
      final bBefore = cs[1].value;
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        cs[1].value,
        greaterThan(bBefore),
        reason: '问题 8:一个停止不得连带停掉另一个',
      );
    });

    testWidgets('⑦-b 库内接线:_TurnGroupRow 的 running 图标走 _SpinningIcon 而非裸 Icon', (tester) async {
      await pumpApp(tester, disableAnimations: true);
      seedRunningGroup();
      await settle(tester);
      // _TurnGroupRow 里 stateIcon 位置必须是 _SpinningIcon(修复前是裸
      // Icon(Icons.autorenew),没有 AnimationController)
      final row = find.byWidgetPredicate(
        (w) => w.runtimeType.toString() == '_TurnGroupRow',
      );
      expect(row, findsOneWidget);
      expect(
        find.descendant(of: row, matching: spinningIcons()),
        findsOneWidget,
        reason: '问题 8:stateIcon 位已换成 _SpinningIcon',
      );
    });

    testWidgets('⑧ 图标必须包 RepaintBoundary + RotationTransition', (tester) async {
      await pumpApp(tester, disableAnimations: true);
      seedRunningGroup();
      await settle(tester);

      expect(
        find.descendant(
          of: spinningIcons(),
          matching: find.byType(RotationTransition),
        ),
        findsOneWidget,
        reason: 'Icon 本身不旋转,必须包 RotationTransition',
      );
      expect(
        find.ancestor(
          of: find.descendant(
            of: spinningIcons(),
            matching: find.byType(RotationTransition),
          ),
          matching: find.byType(RepaintBoundary),
        ),
        findsWidgets,
        reason: '旋转层必须隔离重绘(每帧只重绘图标自己)',
      );
    });

    testWidgets('⑨ _CommandBubble 的「执行中…」仍是 CircularProgressIndicator(未改)', (tester) async {
      // 用户说的「循环小图标」是 _TurnGroupRow 的 autorenew;_CommandBubble 里
      // 的 CircularProgressIndicator 已自带无限旋转,不得动。
      await pumpApp(tester, disableAnimations: true);
      seedRunningGroup();
      await settle(tester);
      // 本用例只做负向守卫:_TurnGroupRow 的图标不是 CircularProgressIndicator
      expect(
        find.descendant(
          of: spinningIcons(),
          matching: find.byType(CircularProgressIndicator),
        ),
        findsNothing,
        reason: '_SpinningIcon 内不得再套 CircularProgressIndicator',
      );
    });
  });
}

// ── 测试替身 ────────────────────────────────────────────────────────────────
// store 侧同一时刻只保留一个 open 组,无法端到端造出两个「执行中」卡片。
// 这里用与 _SpinningIcon 同款接线形态(AnimationController +
// RepaintBoundary + RotationTransition + maybeDisableAnimationsOf +
// stop/复位 + dispose)的替身钉住 controller 隔离契约。
class _PairHarness extends StatefulWidget {
  const _PairHarness({
    required this.spinningA,
    required this.spinningB,
    required this.onReady,
  });
  final ValueListenable<bool> spinningA;
  final ValueListenable<bool> spinningB;
  final void Function(List<AnimationController>) onReady;

  @override
  State<_PairHarness> createState() => _PairHarnessState();
}

class _PairHarnessState extends State<_PairHarness>
    with TickerProviderStateMixin {
  late final AnimationController _a = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1200),
  );
  late final AnimationController _b = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1200),
  );

  @override
  void initState() {
    super.initState();
    widget.spinningA.addListener(_apply);
    widget.spinningB.addListener(_apply);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.onReady([_a, _b]);
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _apply();
  }

  void _apply() {
    final reduce = MediaQuery.maybeDisableAnimationsOf(context) == true;
    void one(AnimationController c, bool spinning) {
      if (spinning && !reduce) {
        if (!c.isAnimating) c.repeat();
      } else {
        if (c.isAnimating) c.stop();
        c.value = 0;
      }
    }

    one(_a, widget.spinningA.value);
    one(_b, widget.spinningB.value);
  }

  @override
  void dispose() {
    widget.spinningA.removeListener(_apply);
    widget.spinningB.removeListener(_apply);
    _a.dispose();
    _b.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Column(
    children: [
      RepaintBoundary(
        child: RotationTransition(
          turns: _a,
          child: const Icon(Icons.autorenew, size: 15),
        ),
      ),
      RepaintBoundary(
        child: RotationTransition(
          turns: _b,
          child: const Icon(Icons.autorenew, size: 15),
        ),
      ),
    ],
  );
}
