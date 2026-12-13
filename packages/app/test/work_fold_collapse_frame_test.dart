// 2026-12-07 折叠向（展开→折叠）帧级回归。
//
// 用户现象：约 10% 的折叠，第二次点击（收起）时视口上跳 2-3 行，偶发。
// 根因两条（都在 store 之外的锚定层）：
// 1) pin 的 offsetInRow 用点击时的 _itemHeights 缓存算行顶——缓存是「上次
//    layout 上报」的值，一旦与实测行高不一致，误差会被自检吸收成真实行内
//    偏移，布局期按错误偏移钉回 = 首帧上跳（探针注入 +50px 复现 -50px）。
//    修法：点击时用 rowBox.size.height 实测行高算 offsetInRow。
// 2) 收起向预跳直接吃 _expandHeightCache，而缓存指纹不含文件卡 `_allOpen`
//    这类本地展开态——展开态变了仍命中旧 H，预跳多跳一截。修法：缓存绑定
//    「展开态行高」(_expandOpenHeight)，收起向命中前校验，不一致就不预跳
//    （交给 postFrame，它按渲染后真实位置反推）。
//
// 断言口径与 work_viewport_layout_measure_test 一致：只 pump() 一帧就断言
// header 屏幕 y 与点击前偏差 ≤1px（postFrame 的 jumpTo 不会同帧重排）。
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

  Future<void> pumpApp(WidgetTester tester) async {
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
  Finder toolRow() =>
      find.byWidgetPredicate((w) => w.runtimeType.toString() == '_ToolRow');
  Finder procBlock() => find.byWidgetPredicate(
    (w) =>
        w.runtimeType.toString() == '_WorkBlockTile' &&
        (w as dynamic).block is WorkProcessBlock,
  );

  ScrollableState listScrollable(WidgetTester tester) => tester
      .state<ScrollableState>(
        find
            .descendant(
              of: find.byType(ListView),
              matching: find.byType(Scrollable),
            )
            .first,
      );

  Future<void> tapHead(WidgetTester tester, Finder f, {double dy = 10}) async {
    final r = tester.getRect(f);
    await tester.tapAt(Offset(r.left + r.width / 2, r.top + dy));
  }

  void seedHistory() {
    for (var i = 0; i < 30; i++) {
      work.debugIngestEventForTest(userEvent(i, '历史消息 $i ' * 10, 'r$i'));
    }
  }

  void seedTurn() {
    ingest(1000, 'turn/start', {'turn': 1});
    for (var i = 0; i < 4; i++) {
      ingest(
        1001 + i * 2,
        'tool/call',
        toolCall('c$i', 'read', '{"path":"a$i"}'),
      );
      ingest(1002 + i * 2, 'tool/result', toolResult('c$i', 'read 完成'));
    }
    ingest(1100, 'assistant/message', note('叙述'));
    ingest(1101, 'turn/end', {'turn': 1, 'reason': {'kind': 'completed'}});
  }

  /// 组之后再加 20 条消息：让目标组下方有内容，可被推到视口顶部。
  void seedAfter() {
    for (var i = 0; i < 20; i++) {
      ingest(2000 + i, 'user/message', {
        'content': [
          {'type': 'text', 'text': '后续消息 $i ' * 8},
        ],
        'source': {'kind': 'user', 'rpcId': 'q$i'},
        'role': 'user',
        'id': 'q$i',
      });
    }
  }

  /// 底部浮层(输入卡等)盖住列表最后 [dockH] dp,测试的「可见区」必须扣掉
  /// 这一截,否则目标停在浮层后面、点击会落到浮层上。
  double listBottomPad(WidgetTester tester) {
    final chat = tester.state<State>(
      find.byWidgetPredicate((w) => w.runtimeType.toString() == '_ChatView'),
    );
    return (chat as dynamic).debugListBottomPadForTest() as double;
  }

  Future<bool> bringIntoView(
    WidgetTester tester,
    ScrollableState s,
    Finder target,
  ) async {
    final listRect = tester.getRect(find.byType(ListView));
    final visibleBottom = listRect.bottom - listBottomPad(tester);
    for (var round = 0; round < 6; round++) {
      s.position.jumpTo(s.position.maxScrollExtent);
      await tester.pump();
      for (var k = 0; k < 300; k++) {
        if (target.evaluate().isNotEmpty) {
          final r = tester.getRect(
            target.evaluate().length == 1 ? target : target.first,
          );
          if (r.top >= listRect.top + 8 && r.bottom <= visibleBottom) {
            return true;
          }
        }
        final next = s.position.pixels - 40;
        if (next <= 0) break;
        s.position.jumpTo(next);
        await tester.pump();
      }
    }
    return false;
  }

  /// 把目标推到视口顶部附近（dy∈[2,30]）。reverse 实测：pixels 增大=内容下移。
  Future<bool> bringToTop(
    WidgetTester tester,
    ScrollableState s,
    Finder target,
  ) async {
    final listRect = tester.getRect(find.byType(ListView));
    for (var k = 0; k < 400; k++) {
      if (target.evaluate().isEmpty) break;
      final r = tester.getRect(
        target.evaluate().length == 1 ? target : target.first,
      );
      if (r.top >= listRect.top + 2 && r.top <= listRect.top + 30) return true;
      final step = r.top > listRect.top + 30 ? -20.0 : 20.0;
      final next = (s.position.pixels + step)
          .clamp(0.0, s.position.maxScrollExtent)
          .toDouble();
      if ((next - s.position.pixels).abs() < 0.01) break;
      s.position.jumpTo(next);
      await tester.pump();
    }
    return false;
  }

  group('折叠向(展开→折叠)首帧不跳', () {
    testWidgets('主折叠:展开后再折叠,header 首帧不动', (tester) async {
      await pumpApp(tester);
      seedHistory();
      seedTurn();
      await tester.pumpAndSettle();
      final s = listScrollable(tester);
      expect(await bringIntoView(tester, s, turnWrap()), isTrue);

      await tapHead(tester, turnWrap(), dy: 15);
      await tester.pumpAndSettle();
      final before = tester.getRect(turnWrap()).top;
      await tapHead(tester, turnWrap(), dy: 15);
      await tester.pump();
      expect(
        (tester.getRect(turnWrap()).top - before).abs(),
        lessThanOrEqualTo(1.0),
        reason: '收起首帧:header 必须还在原位',
      );
      await tester.pumpAndSettle();
      expect(
        (tester.getRect(turnWrap()).top - before).abs(),
        lessThanOrEqualTo(1.0),
        reason: '收起终值同样不许漂移',
      );
    });

    testWidgets('次级过程块:展开后再折叠,header 首帧不动', (tester) async {
      await pumpApp(tester);
      seedHistory();
      seedTurn();
      await tester.pumpAndSettle();
      final s = listScrollable(tester);
      await tester.tap(turnWrap());
      await tester.pumpAndSettle();
      expect(await bringIntoView(tester, s, procBlock()), isTrue);

      await tapHead(tester, procBlock(), dy: 8);
      await tester.pumpAndSettle();
      final before = tester.getRect(procBlock()).top;
      await tapHead(tester, procBlock(), dy: 8);
      await tester.pump();
      expect(
        (tester.getRect(procBlock()).top - before).abs(),
        lessThanOrEqualTo(1.0),
      );
      await tester.pumpAndSettle();
      expect(
        (tester.getRect(procBlock()).top - before).abs(),
        lessThanOrEqualTo(1.0),
      );
    });

    testWidgets('块内工具行:展开后再折叠,header 首帧不动', (tester) async {
      await pumpApp(tester);
      seedHistory();
      seedTurn();
      await tester.pumpAndSettle();
      final s = listScrollable(tester);
      await tester.tap(turnWrap());
      await tester.pumpAndSettle();
      await bringIntoView(tester, s, procBlock());
      await tapHead(tester, procBlock(), dy: 8);
      await tester.pumpAndSettle();
      expect(await bringIntoView(tester, s, toolRow()), isTrue);

      await tapHead(tester, toolRow().first);
      await tester.pumpAndSettle();
      final before = tester.getRect(toolRow().first).top;
      await tapHead(tester, toolRow().first);
      await tester.pump();
      expect(
        (tester.getRect(toolRow().first).top - before).abs(),
        lessThanOrEqualTo(1.0),
      );
      await tester.pumpAndSettle();
      expect(
        (tester.getRect(toolRow().first).top - before).abs(),
        lessThanOrEqualTo(1.0),
      );
    });

    testWidgets('折叠条靠视口顶部:展开后再折叠仍不跳', (tester) async {
      await pumpApp(tester);
      seedHistory();
      seedTurn();
      seedAfter();
      await tester.pumpAndSettle();
      final s = listScrollable(tester);
      expect(await bringIntoView(tester, s, turnWrap()), isTrue);
      await tapHead(tester, turnWrap(), dy: 15);
      await tester.pumpAndSettle();
      expect(
        await bringToTop(tester, s, turnWrap()),
        isTrue,
        reason: '前置:组头停在视口顶部附近',
      );
      final before = tester.getRect(turnWrap()).top;
      await tapHead(tester, turnWrap(), dy: 8);
      await tester.pump();
      expect(
        (tester.getRect(turnWrap()).top - before).abs(),
        lessThanOrEqualTo(1.0),
        reason: '靠顶折叠:预跳/钉回必须精确,否则行会被 SliverList 回收',
      );
      await tester.pumpAndSettle();
      expect((tester.getRect(turnWrap()).top - before).abs(), lessThanOrEqualTo(1.0));
    });

    testWidgets('行高缓存与实测不一致:offsetInRow 必须用实测(判别性)', (tester) async {
      await pumpApp(tester);
      seedHistory();
      seedTurn();
      await tester.pumpAndSettle();
      final s = listScrollable(tester);
      expect(await bringIntoView(tester, s, turnWrap()), isTrue);
      await tapHead(tester, turnWrap(), dy: 15);
      await tester.pumpAndSettle();

      final chat = tester.state<State>(
        find.byWidgetPredicate((w) => w.runtimeType.toString() == '_ChatView'),
      );
      final heights =
          (chat as dynamic).debugHeightsForTest() as Map<String, double>;
      final key = heights.keys.firstWhere((k) => k.startsWith('turnwrap-'));
      final real = heights[key]!;
      // 注入 +50px 行高缓存(模拟缓存与实测不一致)。
      (chat as dynamic).debugOverrideHeightForTest(key, real + 50);

      final before = tester.getRect(turnWrap()).top;
      await tapHead(tester, turnWrap(), dy: 15);
      await tester.pump();
      // 旧实现 offsetInRow 会吸收这 50px,布局期按错误偏移钉回 = 首帧上跳 50。
      expect(
        (tester.getRect(turnWrap()).top - before).abs(),
        lessThanOrEqualTo(1.0),
        reason: 'offsetInRow 必须用点击时实测行高,不能用 _itemHeights 缓存',
      );
    });

    testWidgets('文件卡展开态变化后折叠:缓存不命中,不预跳错位', (tester) async {
      await pumpApp(tester);
      seedHistory();
      ingest(1000, 'turn/start', {'turn': 1});
      for (var i = 0; i < 6; i++) {
        ingest(1001 + i * 2, 'tool/call', {
          'callId': 'c$i',
          'name': 'edit',
          'arguments': {'path': 'lib/a$i.dart'},
        });
        ingest(1002 + i * 2, 'tool/result', toolResult('c$i', 'ok'));
      }
      ingest(1100, 'assistant/message', note('叙述'));
      ingest(1101, 'turn/end', {'turn': 1, 'reason': {'kind': 'completed'}});
      seedAfter();
      await tester.pumpAndSettle();
      final s = listScrollable(tester);
      expect(await bringIntoView(tester, s, turnWrap()), isTrue);

      // 展开组 → 展开文件卡全部 6 行 → 折叠组(缓存含 6 行)
      await tapHead(tester, turnWrap(), dy: 15);
      await tester.pumpAndSettle();
      final moreBtn = find.text('全部 6 个文件');
      expect(moreBtn, findsOneWidget, reason: '前置:文件卡折叠按钮存在');
      await bringIntoView(tester, s, moreBtn);
      await tester.tap(moreBtn);
      await tester.pumpAndSettle();
      await bringIntoView(tester, s, turnWrap());
      await tapHead(tester, turnWrap(), dy: 15);
      await tester.pumpAndSettle();

      // 再展开(文件卡 _allOpen 重置为 4 行)→ 推到顶部 → 折叠
      await tapHead(tester, turnWrap(), dy: 15);
      await tester.pumpAndSettle();
      await bringToTop(tester, s, turnWrap());
      final before = tester.getRect(turnWrap()).top;
      await tapHead(tester, turnWrap(), dy: 8);
      await tester.pump();
      expect(
        (tester.getRect(turnWrap()).top - before).abs(),
        lessThanOrEqualTo(1.0),
        reason: '文件卡展开态变了,旧展开高度缓存必须失效(否则预跳多跳)',
      );
    });
  });
}
