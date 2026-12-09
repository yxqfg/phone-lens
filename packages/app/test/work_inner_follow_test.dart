// 问题 1:思考链折叠内「跟随流式」回归。
//
// 根因(修复前):内嵌滚动窗(SingleChildScrollView(primary:false +
// ClampingScrollPhysics))没有 controller,用隐式内部 controller,展开瞬间
// 无法置底;且没有任何跟随状态机——流式增量只让内容变高,pixels 不动,
// 新内容永远出现在视口下方。
//
// 修复后的契约:
//  ① 每块一个自己的 ScrollController(_WorkBlockTile 由 Stateless 改 Stateful,
//     primary 必须保持 false,否则与显式 controller 冲突断言);
//  ② 展开瞬间默认跟随,首帧 postFrame 置底(jumpTo,不用 animateTo——50ms
//     增量节奏下动画会被打断抖动);
//  ③ 只有「用户主动上滑」才取消跟随:判据 = ScrollUpdateNotification.
//     dragDetails != null && scrollDelta < 0。不能用 pixels 方向判断
//     (jumpTo 走 forcePixels、dragDetails 为 null);也不能只判
//     dragDetails != null(用户往下扒想追上输出时不应取消);
//  ④ 手指松开(ScrollEnd)按阈值 T = clamp(72 + 0.35×growthRate, 72, 220)
//     判定是否恢复跟随;
//  ⑤ 取消态下增量绝不动 pixels,新内容在视口下方静默累积。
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

  // ── 纯函数:恢复阈值 ──────────────────────────────────────────────────────
  group('问题 1 恢复阈值纯函数', () {
    test('① 无输出时 T = 72px(≈4.3 行,不会把半屏阅读的用户拽走)', () {
      expect(workInnerFollowThreshold(0), 72.0);
    });

    test('② 低速输出 T ≈ 107px(72 + 0.35×100)', () {
      expect(workInnerFollowThreshold(100), closeTo(107.0, 0.01));
    });

    test('③ 高速输出被上界 220 钳住(≈13 行,不覆盖整个 360px 窗口)', () {
      expect(workInnerFollowThreshold(1000), 220.0);
      expect(workInnerFollowThreshold(100000), 220.0,
          reason: '上界保证用户永远有上半部分自由翻看的空间');
    });

    test('④ 非法/负速率退化到基准 72', () {
      expect(workInnerFollowThreshold(double.nan), 72.0, reason: 'nan 按 0 算');
      expect(workInnerFollowThreshold(-500), 72.0,
          reason: '负速率(内容在缩)由 clamp 下界兜住');
    });

    test('⑤ 阈值单调不减:增速越快恢复区越宽', () {
      var prev = 0.0;
      for (var rate = 0.0; rate <= 600; rate += 25) {
        final t = workInnerFollowThreshold(rate);
        expect(t, greaterThanOrEqualTo(prev));
        prev = t;
      }
      expect(prev, 220.0, reason: 'rate=600 已封顶');
    });

    test('⑥ 阈值绝不用外层主列表的 kWorkBottomEpsilon(2.0)', () {
      // 2px 对"用户想翻看"太紧,等于要求精确停在底部;内层基准必须宽得多。
      expect(workInnerFollowThreshold(0), greaterThan(kWorkBottomEpsilon * 10));
      expect(kWorkInnerFollowBase, 72.0);
      expect(kWorkInnerFollowMax, 220.0);
      expect(kWorkInnerFollowRateGain, 0.35);
    });
  });

  // ── widget 端到端 ────────────────────────────────────────────────────────
  void ingest(int seq, String type, Map<String, dynamic> data) => work
      .debugIngestEventForTest({
        'type': type,
        'seq': seq,
        'time': 1700000000000 + seq,
        'data': data,
      });

  /// stream_frame start(开启 live 块流;step 决定 liveKey = S:turn:1:r:<step>)。
  void streamStart(int turn, int step) => work.feedFrameForTest({
    'type': 'stream_frame',
    'sessionId': 'S',
    'frame': {
      'type': 'start',
      'attemptId': 'a$turn-$step',
      'revision': 1,
      'turn': turn,
      'step': step,
    },
  });

  /// reasoning-delta 增量(经 50ms flush 定时器写块 notifier)。
  void reasoningChunk(String text) => work.feedFrameForTest({
    'type': 'stream_frame',
    'sessionId': 'S',
    'frame': {
      'type': 'chunk',
      'chunk': {'type': 'reasoning-delta', 'text': text},
    },
  });

  /// 等 store 的 50ms flush 定时器跑一拍。
  ///
  /// **用 tester.pump(假时间)而非 runAsync + Future.delayed**:store 的 flush
  /// Timer 是在 fake-async 区创建的,只有推进假时间才会触发;真实时间等待会
  /// 让用例挂死。
  Future<void> flushTick(WidgetTester tester) async {
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump();
  }

  /// running 工具行有 CircularProgressIndicator,pumpAndSettle 永不稳定。
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  /// 推一批增量并让 flush 定时器跑完(每个 chunk 之间留出采样间隔,让
  /// _WorkBlockTileState._onStreamGrow 采到真实的 growthRate)。
  Future<void> pumpGrowth(
    WidgetTester tester, {
    required int chunks,
    required String chunk,
  }) async {
    for (var i = 0; i < chunks; i++) {
      reasoningChunk(chunk);
      await flushTick(tester);
      await tester.pump();
    }
    await settle(tester);
  }

  Future<LensStore> pumpApp(WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final store = LensStore(await SharedPreferences.getInstance());
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (c) => MediaQuery(
            // 测试环境声明"减少动态效果":_Cursor / _SpinningIcon 的无限 repeat
            // 动画会让 pumpAndSettle 永不收敛(与 work_interaction_test 同款)。
            data: MediaQuery.of(c).copyWith(disableAnimations: true),
            child: WorkScreen(store: store),
          ),
        ),
      ),
    );
    work.subscribe('S');
    await tester.pump();
    return store;
  }

  Finder turnWrap() => find.byWidgetPredicate(
    (w) => w.runtimeType.toString() == '_TurnGroupRow',
  );
  Finder procBlock() => find.byWidgetPredicate(
    (w) =>
        w.runtimeType.toString() == '_WorkBlockTile' &&
        (w as dynamic).block is WorkProcessBlock,
  );

  /// 内嵌滚动窗的 ScrollableState(块展开后才存在)。
  ScrollableState innerScrollable(WidgetTester tester) => tester
      .state<ScrollableState>(
        find
            .descendant(
              of: find.byType(SingleChildScrollView),
              matching: find.byType(Scrollable),
            )
            .first,
      );

  /// 需求4返修:底部过程预览框也是一个 SingleChildScrollView(树序在列表
  /// 之后)。折叠块的内嵌窗口排在前面,拖拽目标取第一个。
  Finder innerScrollView() => find.byType(SingleChildScrollView).first;

  Future<void> tapHead(WidgetTester tester, Finder f, {double dy = 10}) async {
    final r = tester.getRect(f);
    await tester.tapAt(Offset(r.left + r.width / 2, r.top + dy));
  }

  /// 铺一个 open 组(流式中)+ 展开组与过程块,让内嵌滚动窗出现在树上。
  /// live 思考链走真实 stream_frame(块 liveKey = 'S:turn:1:r:1')。
  ///
  /// 不铺历史消息:外层有可滚空间时组头可能被挤出视口,tapAt 落空;内嵌
  /// 窗口才是观测对象,外层不需要可滚。
  Future<void> seedOpenGroupWithLongReasoning(WidgetTester tester) async {
    ingest(1000, 'turn/start', {'turn': 1});
    streamStart(1, 1);
    reasoningChunk('思考链第一段\n' * 80);
    await flushTick(tester);
    // 无 turn/end = open 组(流式中)
    await settle(tester);
    // 先展开主折叠,再展开过程块
    await tapHead(tester, turnWrap(), dy: 15);
    await settle(tester);
    expect(procBlock(), findsWidgets, reason: '前置:组已展开,过程块可见');
    await tapHead(tester, procBlock().first, dy: 8);
    await settle(tester);
  }

  testWidgets('⑦ 展开瞬间默认置底:内层 pixels == maxScrollExtent', (tester) async {
    await pumpApp(tester);
    await seedOpenGroupWithLongReasoning(tester);

    final inner = innerScrollable(tester);
    expect(
      inner.position.pixels,
      closeTo(inner.position.maxScrollExtent, 1.0),
      reason: '问题 1:展开后默认跟随 → 首帧 postFrame 已置底(jumpTo)',
    );
    expect(
      inner.position.maxScrollExtent,
      greaterThan(50.0),
      reason: '前置:内容确实超出封顶窗口(否则没有可滚空间,断言无意义)',
    );
  });

  testWidgets('⑧ 用户主动上滑 → 取消跟随;后续增量不再动 pixels', (tester) async {
    await pumpApp(tester);
    await seedOpenGroupWithLongReasoning(tester);

    final inner = innerScrollable(tester);
    final max0 = inner.position.maxScrollExtent;
    expect(inner.position.pixels, closeTo(max0, 1.0), reason: '前置:已置底');

    // 用户上滑(dy > 0 = 手指向下拉 = 内容向上走 = pixels 减小)
    await tester.drag(innerScrollView(), const Offset(0, 160));
    await tester.pump();
    final pxAfterDrag = inner.position.pixels;
    expect(
      pxAfterDrag,
      lessThan(max0 - 20),
      reason: '前置:上滑确实离开了底部',
    );

    // 增量:走真实 stream_frame → 块 notifier → VLB,验证取消态不动 pixels
    await pumpGrowth(tester, chunks: 4, chunk: '新增流式内容\n' * 20);

    expect(
      inner.position.pixels,
      closeTo(pxAfterDrag, 1.0),
      reason: '问题 1:取消跟随后增量绝不动 pixels,新内容在视口下方静默累积',
    );
    expect(
      inner.position.maxScrollExtent,
      greaterThan(max0),
      reason: '前置:增量确实让内容变高了(否则"pixels 不变"是空断言)',
    );
  });

  testWidgets('⑨ 手指松开且距底 ≤ T → 恢复跟随并置底', (tester) async {
    await pumpApp(tester);
    await seedOpenGroupWithLongReasoning(tester);

    final inner = innerScrollable(tester);
    final max0 = inner.position.maxScrollExtent;
    expect(inner.position.pixels, closeTo(max0, 1.0), reason: '前置:已置底');

    // 只上滑一点点(60px < T 基准 72)→ 松手仍在恢复区内
    await tester.drag(innerScrollView(), const Offset(0, 60));
    await settle(tester);

    expect(
      inner.position.pixels,
      closeTo(inner.position.maxScrollExtent, 1.0),
      reason: '问题 1:距底 ≤ T(72 基准)→ ScrollEnd 恢复跟随并置底',
    );
  });

  testWidgets('⑩ 手指松开且距底 > T → 保持自由翻看,不恢复跟随', (tester) async {
    await pumpApp(tester);
    await seedOpenGroupWithLongReasoning(tester);

    final inner = innerScrollable(tester);
    final max0 = inner.position.maxScrollExtent;
    expect(inner.position.pixels, closeTo(max0, 1.0), reason: '前置:已置底');

    // 上滑 200px(> 上界 220? 不:200 < 220;但增速为 0 时 T = 72)
    await tester.drag(innerScrollView(), const Offset(0, 200));
    await settle(tester);
    final pxAfterDrag = inner.position.pixels;
    expect(
      pxAfterDrag,
      lessThan(max0 - 100),
      reason: '前置:上滑确实离开了底部(距底 > 72 基准阈值)',
    );

    // 增量后 pixels 仍不变(未恢复跟随)
    await pumpGrowth(tester, chunks: 4, chunk: '再新增一段\n' * 10);

    expect(
      inner.position.pixels,
      closeTo(pxAfterDrag, 1.0),
      reason: '问题 1:距底 > T → 保持自由翻看,增量不动 pixels',
    );
  });

  testWidgets('⑪ 程序滚动(jumpTo)不取消跟随:dragDetails 为 null', (tester) async {
    await pumpApp(tester);
    await seedOpenGroupWithLongReasoning(tester);

    final inner = innerScrollable(tester);
    final max0 = inner.position.maxScrollExtent;

    // 代码侧 jumpTo(无 dragDetails)——不得被判成"用户上滑"
    inner.position.jumpTo(0);
    await tester.pump();
    expect(inner.position.pixels, closeTo(0, 1.0), reason: '前置:jumpTo 生效');

    // 增量到来:仍处于跟随态 → 置底(说明 jumpTo 没把 _follow 打掉)
    await pumpGrowth(tester, chunks: 4, chunk: '增量\n' * 10);

    expect(
      inner.position.pixels,
      closeTo(inner.position.maxScrollExtent, 1.0),
      reason: '问题 1:jumpTo 无 dragDetails,不得污染跟随判定',
    );
    expect(inner.position.maxScrollExtent, greaterThan(max0));
  });

  testWidgets('⑫ 下扒不取消跟随:恢复区内松手后增量仍置底', (tester) async {
    await pumpApp(tester);
    await seedOpenGroupWithLongReasoning(tester);

    final inner = innerScrollable(tester);
    final max0 = inner.position.maxScrollExtent;
    expect(inner.position.pixels, closeTo(max0, 1.0), reason: '前置:已置底');

    // 上滑 200 → 取消跟随(距底 200 > T 基准 72)
    await tester.drag(innerScrollView(), const Offset(0, 200));
    await settle(tester);
    expect(
      inner.position.maxScrollExtent - inner.position.pixels,
      greaterThan(72),
      reason: '前置:已离开底部且在恢复区外(跟随已取消)',
    );

    // 下扒 150(scrollDelta > 0)→ 距底 ≈ 50 ≤ T → ScrollEnd 恢复跟随
    await tester.drag(innerScrollView(), const Offset(0, -150));
    await settle(tester);
    expect(
      inner.position.pixels,
      closeTo(inner.position.maxScrollExtent, 1.0),
      reason: '问题 1:下扒 scrollDelta > 0 本身不取消跟随;松手距底 ≤ T 恢复置底',
    );

    // 已在底部再下扒(被 clamp,无位移)——不得把跟随打掉
    await tester.drag(innerScrollView(), const Offset(0, -80));
    await settle(tester);

    // 增量仍置底 = 跟随态完好(下扒没有取消跟随)
    await pumpGrowth(tester, chunks: 4, chunk: '增量\n' * 10);
    expect(
      inner.position.pixels,
      closeTo(inner.position.maxScrollExtent, 1.0),
      reason: '问题 1:下扒不取消跟随——增量后仍在底',
    );
    expect(inner.position.maxScrollExtent, greaterThan(max0));
  });

  testWidgets('⑬ 多个块各自独立 controller:展开两块互不干扰', (tester) async {
    await pumpApp(tester);
    ingest(1000, 'turn/start', {'turn': 1});
    // 两个过程块之间必须有次级输出隔开:相邻过程块会按合并语义并成一个块
    // (合并后只剩一个内嵌窗口,测不到「各自独立 controller」)。
    // step 1 = 思考链 + 过程叙述(带 tool-call → 留在组内成次级输出);
    // step 2 = 另一段思考链。两段思考都足够长,展开后各自可滚。
    ingest(1001, 'assistant/message', {
      'turn': 1,
      'step': 1,
      'message': {
        'role': 'assistant',
        'content': [
          {'type': 'reasoning', 'text': '步骤 1 思考\n' * 60},
          {'type': 'tool-call', 'callId': 'c1', 'name': 'read'},
        ],
      },
    });
    ingest(1002, 'assistant/message', {
      'turn': 1,
      'step': 1,
      'message': {
        'role': 'assistant',
        'content': [
          {'type': 'text', 'text': '步骤 1 叙述'},
          {'type': 'tool-call', 'callId': 'c1', 'name': 'read'},
        ],
      },
    });
    ingest(1003, 'assistant/message', {
      'turn': 1,
      'step': 2,
      'message': {
        'role': 'assistant',
        'content': [
          {'type': 'reasoning', 'text': '步骤 2 思考\n' * 60},
          {'type': 'tool-call', 'callId': 'c2', 'name': 'read'},
        ],
      },
    });
    await settle(tester);
    await tapHead(tester, turnWrap(), dy: 15);
    await settle(tester);
    final blocks = procBlock();
    expect(blocks, findsNWidgets(2), reason: '前置:两个过程块');
    for (var i = 0; i < 2; i++) {
      await tapHead(tester, blocks.at(i), dy: 8);
      await settle(tester);
    }
    // 两个内嵌窗口各自置底,互不影响
    final inners = tester
        .stateList<ScrollableState>(
          find.descendant(
            of: find.byType(SingleChildScrollView),
            matching: find.byType(Scrollable),
          ),
        )
        .toList();
    expect(inners.length, greaterThanOrEqualTo(2), reason: '前置:两个内嵌窗口');
    var checked = 0;
    for (final s in inners) {
      if (s.position.maxScrollExtent <= 1) continue;
      checked++;
      expect(
        s.position.pixels,
        closeTo(s.position.maxScrollExtent, 1.0),
        reason: '问题 1:每块自己的 controller,两块各自置底',
      );
    }
    expect(checked, greaterThanOrEqualTo(2), reason: '前置:两个窗口都有可滚空间');
  });
}
