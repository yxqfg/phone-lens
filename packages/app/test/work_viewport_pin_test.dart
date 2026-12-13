// 视口「针戳」回归(问题 3 + 问题 5):
//
// 问题 3(渐进偏移):任意级别折叠(主折叠 / 次级过程块 / 工具调用块)点击后,
// 被点击 header 的屏幕绝对 y 必须保持不变。根因 = 次级过程块(旧
// _WorkBlockTile)直连 setBlockExpanded,完全绕过锚定补偿 → 块展开把块头顶走
// ΔH(实测 -148px)。
//
// 问题 5(瞬移最顶):正在输出时点折叠,列表瞬移到所有轮次最顶。根因 = 预补偿
// H_est 远超真实 ΔH(展开区被 ConstrainedBox 封顶),预跳越过旧
// maxScrollExtent 后被下一帧 applyContentDimensions 硬 clamp 回 max = 会话
// 最顶(实测预跳 3246 → 被钳到 2277 = 最上头)。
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

  /// running 工具行有 CircularProgressIndicator,pumpAndSettle 永不稳定。
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  /// 把 target 滚进外层列表视口(以 ListView 的真实 rect 判定,不用魔法数:
  /// 内嵌滚动窗口被 ConstrainedBox 封顶后,目标可能只能落在视口下半部)。
  /// 从最旧端往最新端扫,命中「完整落在列表可视区内」即停。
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
          final r = tester.getRect(target);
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
    s.position.jumpTo(0);
    await tester.pump();
    if (target.evaluate().isEmpty) return false;
    final r = tester.getRect(target);
    return r.top >= listRect.top + 8 && r.bottom <= visibleBottom;
  }

  /// 长历史铺底(让 maxScrollExtent 足够大,"跳到最顶"可观测)。
  void seedHistory() {
    for (var i = 0; i < 30; i++) {
      work.debugIngestEventForTest(userEvent(i, '历史消息 $i ' * 10, 'r$i'));
    }
  }

  group('pin 纯函数', () {
    test('workAnchoredPinClamp:补偿目标被钳到最旧端时回退到点击前位置', () {
      // p2 贴在 max 附近且比点击前远跳一屏以上 → 回退 pixelsBefore(不跳顶)。
      expect(
        workAnchoredPinClamp(
          pixelsBefore: 0,
          p2: 2277,
          maxScrollExtent: 2277,
          viewportDimension: 600,
        ),
        0.0,
        reason: '问题 5:预跳越界被钳到 max = 会话最顶 → 绝不写,停在点击前',
      );
      // 正常钉回(位移 < 一屏)原样放行。
      expect(
        workAnchoredPinClamp(
          pixelsBefore: 0,
          p2: 148,
          maxScrollExtent: 2837,
          viewportDimension: 600,
        ),
        148.0,
        reason: '问题 3:块级展开的正常钉回量必须放行',
      );
      // 用户本来就在最旧端附近 → 不算跳变,放行。
      expect(
        workAnchoredPinClamp(
          pixelsBefore: 2200,
          p2: 2277,
          maxScrollExtent: 2277,
          viewportDimension: 600,
        ),
        2277.0,
      );
      // 贴底(0 = 最新端)不是「跳顶」,放行。
      expect(
        workAnchoredPinClamp(
          pixelsBefore: 0,
          p2: 0,
          maxScrollExtent: 5000,
          viewportDimension: 600,
        ),
        0.0,
      );
    });

    test('workAnchoredPreJumpOvershoot:仅展开向 + 目标远超旧 max 才放弃', () {
      // 问题 5 场景:预跳 3246 > 旧 max 2234.8 + 视口 600 → 放弃预跳。
      expect(
        workAnchoredPreJumpOvershoot(
          expanding: true,
          pixelsBefore: 0,
          target: 3246,
          maxScrollExtentBefore: 2234.8,
          viewportDimension: 600,
        ),
        isTrue,
      );
      // 正常展开(位移 < 一屏)放行。
      expect(
        workAnchoredPreJumpOvershoot(
          expanding: true,
          pixelsBefore: 0,
          target: 148,
          maxScrollExtentBefore: 2234.8,
          viewportDimension: 600,
        ),
        isFalse,
      );
      // 收起向不适用。
      expect(
        workAnchoredPreJumpOvershoot(
          expanding: false,
          pixelsBefore: 0,
          target: 3246,
          maxScrollExtentBefore: 2234.8,
          viewportDimension: 600,
        ),
        isFalse,
      );
    });
  });

  group('pin 端到端', () {
    // ── 问题 3:主折叠 header 钉住 ───────────────────────────────────────
    testWidgets('P3 主折叠展开/收起:header 屏幕 y 不变', (tester) async {
      await pumpApp(tester);
      seedHistory();
      ingest(1000, 'turn/start', {'turn': 1});
      for (var i = 0; i < 6; i++) {
        ingest(
          1001 + i * 2,
          'tool/call',
          toolCall('c$i', 'read', '{"path":"a$i"}'),
        );
        ingest(1002 + i * 2, 'tool/result', toolResult('c$i', 'read 完成'));
      }
      ingest(1100, 'assistant/message', note('叙述'));
      ingest(1101, 'turn/end', {'turn': 1, 'reason': {'kind': 'completed'}});
      await tester.pumpAndSettle();
      final scrollable = listScrollable(tester);
      expect(
        await bringIntoView(tester, scrollable, turnWrap()),
        isTrue,
        reason: '前置:主折叠头在视口内',
      );
      final before = tester.getRect(turnWrap()).top;
      await tapHead(tester, turnWrap(), dy: 15);
      await tester.pumpAndSettle();
      expect(
        (tester.getRect(turnWrap()).top - before).abs(),
        lessThanOrEqualTo(1.0),
        reason: '问题 3:主折叠展开后 header 顶缘钉回原位 ±1px',
      );
      expect(
        scrollable.position.pixels,
        lessThan(scrollable.position.maxScrollExtent * 0.5),
        reason: '问题 5:绝不跳到最旧端',
      );
    });

    // ── 问题 3b:次级过程块 header 钉住(旧实现 -148px)────────────────────
    testWidgets('P3b 次级过程块展开:header 屏幕 y 不变', (tester) async {
      await pumpApp(tester);
      seedHistory();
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
      await tester.pumpAndSettle();
      final scrollable = listScrollable(tester);
      await tester.tap(turnWrap());
      await tester.pumpAndSettle();
      expect(
        await bringIntoView(tester, scrollable, procBlock()),
        isTrue,
        reason: '前置:过程块头在视口内',
      );
      final before = tester.getRect(procBlock()).top;
      await tapHead(tester, procBlock(), dy: 8);
      await tester.pumpAndSettle();
      expect(
        (tester.getRect(procBlock()).top - before).abs(),
        lessThanOrEqualTo(1.0),
        reason: '问题 3b:块级展开也必须钉住 header(旧实现被顶走 148px)',
      );
      expect(
        scrollable.position.pixels,
        lessThan(scrollable.position.maxScrollExtent * 0.5),
        reason: '问题 5:绝不跳到最旧端',
      );
    });

    // ── 问题 5:运行中的 write 工具(超大 args)展开不得瞬移最顶 ───────────
    testWidgets('P5c 运行中 write 工具超大 args 展开:不瞬移最顶', (tester) async {
      await pumpApp(tester);
      seedHistory();
      ingest(1000, 'turn/start', {'turn': 1});
      final bigArgs =
          '{"path":"a.txt","content":"${'line of file content\\n' * 200}"}';
      ingest(1001, 'tool/call', toolCall('c0', 'write', bigArgs));
      await settle(tester);
      final scrollable = listScrollable(tester);
      await tester.tap(turnWrap());
      await settle(tester);
      expect(
        await bringIntoView(tester, scrollable, procBlock()),
        isTrue,
        reason: '前置:过程块头在视口内',
      );
      await tapHead(tester, procBlock(), dy: 8);
      await settle(tester);
      expect(
        await bringIntoView(tester, scrollable, toolRow()),
        isTrue,
        reason: '前置:工具行在视口内',
      );
      final before = tester.getRect(toolRow()).top;
      await tapHead(tester, toolRow());
      await settle(tester);
      expect(
        (tester.getRect(toolRow()).top - before).abs(),
        lessThanOrEqualTo(1.0),
        reason: '问题 3:工具行展开后自身顶缘钉回原位',
      );
      expect(
        scrollable.position.pixels,
        lessThan(scrollable.position.maxScrollExtent * 0.5),
        reason: '问题 5:预跳越界被钳到 max = 会话最顶(旧实现 100% 复现)',
      );
    });

    // ── 问题 5b:流式正文增长中点工具行 ─────────────────────────────────
    testWidgets('P5b 流式正文增长时点工具行:不瞬移最顶', (tester) async {
      await pumpApp(tester);
      seedHistory();
      ingest(1000, 'turn/start', {'turn': 1});
      ingest(1001, 'tool/call', toolCall('c0', 'write', '{"path":"a.txt"}'));
      await settle(tester);
      final scrollable = listScrollable(tester);
      await tester.tap(turnWrap());
      await settle(tester);
      expect(
        await bringIntoView(tester, scrollable, procBlock()),
        isTrue,
        reason: '前置:过程块头在视口内',
      );
      await tapHead(tester, procBlock(), dy: 8);
      await settle(tester);
      // 流式正文只放 3 行:live 行恒在列表最底(最新端),太长的 live 文本会把
      // 工具行整体挤出视口(被 ListView 回收 → 无法点击,属测试几何前置失败,
      // 不是产品行为)。
      work.streamingText.value = '流式正文\n' * 3;
      await tester.pump(const Duration(milliseconds: 60));
      expect(
        await bringIntoView(tester, scrollable, toolRow()),
        isTrue,
        reason: '前置:工具行在视口内',
      );
      final before = tester.getRect(toolRow()).top;
      await tapHead(tester, toolRow());
      await settle(tester);
      expect(
        (tester.getRect(toolRow()).top - before).abs(),
        lessThanOrEqualTo(1.0),
        reason: '问题 3:流式中工具行展开仍钉住顶缘',
      );
      expect(
        scrollable.position.pixels,
        lessThan(scrollable.position.maxScrollExtent * 0.5),
        reason: '问题 5:绝不跳到最旧端',
      );
    });
  });
}
