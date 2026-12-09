// 跳转漂移回归(三个按钮/轮次列表「越用越不准」)。
//
// 根因三条叠加(本次修复):
// ① _itemHeights 是 build 期快照:本地 State 折叠(_ToolRow._open /
//    _FileEditsCard._allOpen)只 setState 自己、不重建列表,高度变化永远进不了
//    缓存 → 下一次跳转的前缀估计整段偏小;
// ② 跳转学不到高度:跳远时 SliverList 从 index 0 逐个 build 到目标,中间行在
//    postFrame 前就被 finalizeTree 卸载,旧 _report 的 !mounted 守卫全部丢弃;
// ③ estimateJumpPixels/workRoundHeadOffsets 的 farEndPadding=8:最旧端 8px
//    padding 在所有真实行之外,却被计入行顶缘 → 估计链恒偏 8px,靠终验补跳。
//
// 本用例:30+ 回合 → 展开 4 个顶层(本地态)工具行 → 组头折叠/展开若干次 →
// 跳最老轮,断言落点 16±0.5px、_itemHeights 里那几行等于真实高度,再跳回
// 中段/最老轮验证不漂。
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

  Map<String, dynamic> userEvent(int seq, String text, String rpcId) => {
    'type': 'user/message',
    'seq': seq,
    'time': 1700000000000 + seq,
    'data': {
      'content': [
        {'type': 'text', 'text': text},
      ],
      'source': {'kind': 'user', 'rpcId': rpcId},
      'role': 'user',
      'id': rpcId,
    },
  };

  Map<String, dynamic> toolCall(String callId, String name, String args) => {
    'callId': callId,
    'name': name,
    'arguments': args,
  };

  Map<String, dynamic> toolResult(String callId, String text) => {
    'callId': callId,
    'message': {
      'content': [
        {'type': 'text', 'text': text},
      ],
    },
  };

  Map<String, dynamic> note(String text) => {
    'message': {
      'content': [
        {'type': 'text', 'text': text},
      ],
    },
  };

  Future<LensStore> pumpApp(WidgetTester tester) async {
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
    return store;
  }

  Finder turnWrap() => find.byWidgetPredicate(
    (w) => w.runtimeType.toString() == '_TurnGroupRow',
  );
  Finder toolRow() =>
      find.byWidgetPredicate((w) => w.runtimeType.toString() == '_ToolRow');

  ScrollableState listScrollable(WidgetTester tester) => tester
      .state<ScrollableState>(
        find
            .descendant(
              of: find.byType(ListView),
              matching: find.byType(Scrollable),
            )
            .first,
      );

  Map<String, double> heights(WidgetTester tester) {
    final chat = tester.state<State>(
      find.byWidgetPredicate((w) => w.runtimeType.toString() == '_ChatView'),
    );
    return Map<String, double>.of(
      (chat as dynamic).debugHeightsForTest() as Map<String, double>,
    );
  }

  Future<void> jumpToRound(WidgetTester tester, int index) async {
    final chat = tester.state<State>(
      find.byWidgetPredicate((w) => w.runtimeType.toString() == '_ChatView'),
    );
    final future = (chat as dynamic).debugJumpToRoundForTest(index) as Future;
    await tester.pumpAndSettle();
    await future;
    await tester.pumpAndSettle();
  }

  /// 锚行(round 的 user 气泡所在 _MeasuredRow)顶缘相对列表视口顶缘的 dy。
  double anchorTopGap(WidgetTester tester, String marker) {
    final anchor = find.ancestor(
      of: find.textContaining(marker),
      matching: find.byWidgetPredicate(
        (w) => w.runtimeType.toString() == '_MeasuredRow',
      ),
    );
    expect(anchor, findsOneWidget);
    return tester.getRect(anchor).top - tester.getRect(find.byType(ListView)).top;
  }

  /// 点第一个「完整落在视口内」的匹配项(多匹配时按元素树顺序挑)。
  Future<bool> tapFirstVisible(WidgetTester tester, Finder f) async {
    final listRect = tester.getRect(find.byType(ListView));
    for (var i = 0; i < f.evaluate().length; i++) {
      final r = tester.getRect(f.at(i));
      // 只需「折叠头那一条 24px 带」在视口内即可点(整行可能超出一屏)。
      if (r.top >= listRect.top + 2 && r.top + 24 <= listRect.bottom - 2) {
        await tester.tapAt(Offset(r.left + r.width / 2, r.top + 12));
        await tester.pumpAndSettle();
        return true;
      }
    }
    return false;
  }

  /// 32 回合(每回合 user + turn 组:1 工具调用 + 叙述)+ 4 个顶层孤儿工具结果
  /// 行(seq 9001..9004 → 高度键 's9001'..'s9004')。顶层工具行是本地态展开,
  /// 旧实现下它们的高度变化永远进不了 _itemHeights。
  void seedRounds() {
    for (var r = 0; r < 32; r++) {
      work.debugIngestEventForTest(
        userEvent(100 + r * 10, '第 $r 轮问题 ' * 6, 'r$r'),
      );
      ingest(101 + r * 10, 'turn/start', {'turn': r + 1});
      ingest(
        102 + r * 10,
        'tool/call',
        toolCall('c$r', 'read', '{"path":"f$r"}'),
      );
      ingest(103 + r * 10, 'tool/result', toolResult('c$r', 'read 完成 $r'));
      ingest(104 + r * 10, 'assistant/message', note('第 $r 轮回答'));
      ingest(105 + r * 10, 'turn/end', {
        'turn': r + 1,
        'reason': {'kind': 'completed'},
      });
    }
    for (var i = 1; i <= 4; i++) {
      // 孤儿结果(无 turn 上下文)→ 平铺的顶层 'tool' 行。
      ingest(9000 + i, 'tool/result', toolResult('orphan$i', '孤儿结果 $i ' * 12));
    }
  }

  group('跳转漂移回归', () {
    testWidgets('D/B\'/8px:本地折叠进缓存、跳最老轮落 16px、来回跳不漂', (tester) async {
      await pumpApp(tester);
      seedRounds();
      await tester.pumpAndSettle();
      final scrollable = listScrollable(tester);
      expect(
        scrollable.position.maxScrollExtent,
        greaterThan(1000),
        reason: '前置:32 回合内容足够长,跳转有真实位移',
      );
      expect(toolRow(), findsNWidgets(4), reason: '前置:4 个顶层孤儿工具行');

      // ── 步骤 1:记录折叠态高度,逐个展开(本地态,列表不重建)────────────
      final collapsed = <double>[
        for (var i = 0; i < 4; i++) tester.getRect(toolRow().at(i)).height,
      ];
      for (var i = 0; i < 4; i++) {
        // 每次先回贴底(4 个顶层行恒在最新端),再点第 i 行——展开会把后面
        // 未展开的行推出 cacheExtent,不能一次连着点。
        scrollable.position.jumpTo(0);
        await tester.pumpAndSettle();
        await tester.tap(toolRow().at(i));
        await tester.pumpAndSettle();
      }
      scrollable.position.jumpTo(0);
      await tester.pumpAndSettle();
      final expandedReal = <double>[
        for (var i = 0; i < 4; i++) tester.getRect(toolRow().at(i)).height,
      ];
      expect(
        expandedReal.every((h) => h > collapsed[0] + 20),
        isTrue,
        reason: '前置:展开确实让行变高(本地态,列表未重建)',
      );

      // ── 步骤 2:D 断言——布局期实测已把本地折叠后的真实高度写进缓存 ─────
      final h1 = heights(tester);
      final cachedOrphans = [
        for (var i = 1; i <= 4; i++) h1['s${9000 + i}'],
      ];
      expect(cachedOrphans.every((v) => v != null && v > 0), isTrue,
          reason: '4 个顶层工具行都应有高度缓存');
      final cachedSorted = cachedOrphans.cast<double>().toList()..sort();
      final realSorted = [...expandedReal]..sort();
      for (var i = 0; i < 4; i++) {
        expect(
          cachedSorted[i],
          closeTo(realSorted[i], 0.6),
          reason: 'D:本地展开后的真实高度必须进 _itemHeights(旧实现永远是折叠态快照)',
        );
      }
      expect(
        cachedSorted.first,
        greaterThan(collapsed[0] + 20),
        reason: 'D:缓存值不能停在折叠态高度',
      );

      // ── 步骤 3:组头折叠/展开若干次(store 驱动,顺带重测)──────────────
      for (var k = 0; k < 4; k++) {
        var ok = await tapFirstVisible(tester, turnWrap());
        if (!ok) {
          // 视口里全是刚展开的工具行 → 往上滚一段再找组头。
          scrollable.position.jumpTo(
            (scrollable.position.pixels + 400).clamp(
              0.0,
              scrollable.position.maxScrollExtent,
            ),
          );
          await tester.pumpAndSettle();
          ok = await tapFirstVisible(tester, turnWrap());
        }
        expect(ok, isTrue, reason: '前置:视口内应有可点的组头(第 $k 次)');
      }

      // ── 步骤 4:跳最老轮——落点 16px(8px 结构性偏差已消)────────────────
      await jumpToRound(tester, 0);
      expect(
        anchorTopGap(tester, '第 0 轮问题'),
        closeTo(16, 0.5),
        reason: '8px 修正:估计链直接落 16px(旧实现偏 8px,靠终验补跳拉回)',
      );
      expect(
        scrollable.position.pixels,
        greaterThan(600),
        reason: '前置:确实跳到了老端(不是贴底)',
      );

      // ── 步骤 5:来回跳两次,落点不漂(「越用越不准」回归)───────────────
      // 首跳把整条前缀逐个物化实测过(D 的副产品),此时估计链应当自己落准:
      // 最终 pixels 与估计差 ≤0.5px = 没有「动画后再补跳 8px」。
      final chat = tester.state<State>(
        find.byWidgetPredicate((w) => w.runtimeType.toString() == '_ChatView'),
      );
      final est6 =
          (chat as dynamic).debugJumpTargetForRoundForTest(6) as double?;
      expect(est6, isNotNull, reason: '前置:轮次 6 的估计链可算');
      await jumpToRound(tester, 6);
      expect(
        (scrollable.position.pixels - est6!).abs(),
        lessThanOrEqualTo(0.5),
        reason: '8px 修正:估计链自身就是落点(旧实现估计恒多 8px,终验再补跳)',
      );
      expect(anchorTopGap(tester, '第 6 轮问题'), closeTo(16, 0.5),
          reason: '中段落点同样 16px±0.5');
      await jumpToRound(tester, 0);
      expect(
        anchorTopGap(tester, '第 0 轮问题'),
        closeTo(16, 0.5),
        reason: 'B\'/8px:回跳同一轮的落点必须与首跳一致(漂移已被校准吃掉)',
      );
    });
  });
}
