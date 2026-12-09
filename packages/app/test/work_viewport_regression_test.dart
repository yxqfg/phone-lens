// A2 视口跳动回归:
// - 仅最后一轮新会话输出时(模型输出/思维链增长中)点折叠栏,有概率直接回到
//   第一轮(疯狂上弹)。根因:open 组内容还在长,估算/缓存不可信;预跳越界后
//   被 clamp 到 max(= 最旧端)。修复三件:
//   ① open 组不预补偿(_anchoredPreEstimate 直接 null);
//   ② 短会话(maxScrollExtent≈0)展开不预跳(workAnchoredPreJumpImpossible);
//   ③ 展开后钉回目标越界 → 回退到点击前位置(workAnchoredExpandOverflow),
//      绝不 clamp 到最旧端。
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

  group('A2 纯函数', () {
    test('workAnchoredPreJumpImpossible:仅展开向 + maxScrollExtent≈0 成立', () {
      expect(workAnchoredPreJumpImpossible(expanding: true, maxScrollExtent: 0), isTrue);
      expect(workAnchoredPreJumpImpossible(expanding: true, maxScrollExtent: 0.4), isTrue);
      expect(workAnchoredPreJumpImpossible(expanding: true, maxScrollExtent: 0.6), isFalse);
      expect(workAnchoredPreJumpImpossible(expanding: false, maxScrollExtent: 0), isFalse,
          reason: '收起向不适用(maxScrollExtent 单调不增,旧语义保留)');
    });

    test('workAnchoredExpandOverflow:p2Target > max + 0.5 才算越界', () {
      expect(workAnchoredExpandOverflow(p2Target: 100, maxScrollExtent: 50), isTrue);
      expect(workAnchoredExpandOverflow(p2Target: 50.4, maxScrollExtent: 50), isFalse,
          reason: '0.5px 内按 clamp 贴边语义处理,不算越界');
      expect(workAnchoredExpandOverflow(p2Target: 0, maxScrollExtent: 0), isFalse);
    });
  });

  void ingest(int seq, String type, Map<String, dynamic> data) => work
      .debugIngestEventForTest({'type': type, 'seq': seq, 'time': 1700000000000 + seq, 'data': data});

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

  Map<String, dynamic> toolCall(String callId, String name, String args) =>
      {'callId': callId, 'name': name, 'arguments': args};

  Map<String, dynamic> toolResult(String callId, String text) => {
        'callId': callId,
        'message': {
          'content': [
            {'type': 'text', 'text': text}
          ]
        },
      };

  Map<String, dynamic> note(String text) => {
        'message': {
          'content': [
            {'type': 'text', 'text': text}
          ]
        },
      };

  Future<LensStore> pumpApp(WidgetTester tester) async {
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
    return store;
  }

  Finder turnWrap() => find.byWidgetPredicate((w) => w.runtimeType.toString() == '_TurnGroupRow');
  State chatState(WidgetTester tester) =>
      tester.state<State>(find.byWidgetPredicate((w) => w.runtimeType.toString() == '_ChatView'));
  ScrollableState listScrollable(WidgetTester tester) => tester.state<ScrollableState>(
      find.descendant(of: find.byType(ListView), matching: find.byType(Scrollable)).first);
  int writes(State chat) => (chat as dynamic).debugAnchorWriteCountForTest() as int;
  int estimates(State chat) => (chat as dynamic).debugEstimateCallsForTest() as int;

  Future<void> tapGroupHead(WidgetTester tester) async {
    final r = tester.getRect(turnWrap());
    await tester.tapAt(Offset(r.left + r.width / 2, r.top + 15));
  }

  testWidgets('A2-1 短会话展开:视口保持不动(不写像素、不回第一轮)', (tester) async {
    tester.view.physicalSize = const Size(500, 600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await pumpApp(tester);
    ingest(100, 'turn/start', {'turn': 1});
    for (var i = 0; i < 8; i++) {
      ingest(101 + i * 2, 'tool/call', toolCall('c$i', 'read', ''));
      ingest(102 + i * 2, 'tool/result', toolResult('c$i', 'read 完成'));
    }
    ingest(120, 'assistant/message', note('短会话过程叙述'));
    ingest(121, 'turn/end', {'turn': 1, 'reason': {'kind': 'completed'}});
    await tester.pumpAndSettle();
    final state = chatState(tester);
    final scrollable = listScrollable(tester);
    expect(scrollable.position.maxScrollExtent, 0.0, reason: '前置:短会话不可滚');
    await tapGroupHead(tester);
    expect(scrollable.position.pixels, 0.0,
        reason: 'A2:短会话展开不预跳(workAnchoredPreJumpImpossible)');
    await tester.pumpAndSettle();
    expect(scrollable.position.pixels, 0.0, reason: '展开后视口保持,组头随内容上滚');
    expect(writes(state), 0, reason: 'A2:全程无预跳/无回滚写点');
  });

  testWidgets('A2-2 open 组(流式中)展开/收起都不预补偿,不会回到第一轮', (tester) async {
    await pumpApp(tester);
    // 长历史撑出 max,让"回第一轮"可观测
    for (var i = 0; i < 30; i++) {
      work.debugIngestEventForTest(userEvent(i, '历史消息 $i ' * 10, 'r$i'));
    }
    ingest(1000, 'turn/start', {'turn': 1});
    for (var i = 0; i < 4; i++) {
      ingest(1001 + i * 2, 'tool/call', toolCall('c$i', 'read', '{"path":"a$i"}'));
      ingest(1002 + i * 2, 'tool/result', toolResult('c$i', 'read 完成'));
    }
    ingest(1100, 'assistant/message', note('进行中的过程叙述'));
    // 无 turn/end = open 组(模拟流式输出/思维链增长中)
    await tester.pumpAndSettle();
    final state = chatState(tester);
    final scrollable = listScrollable(tester);
    // 贴底(最新轮可见 = 用户点折叠栏的真实场景)
    final px0 = scrollable.position.pixels;
    expect(px0, lessThanOrEqualTo(kWorkBottomEpsilon));
    final est0 = estimates(state);
    expect(turnWrap(), findsOneWidget);

    final before = tester.getRect(turnWrap());
    await tapGroupHead(tester);
    expect(scrollable.position.pixels, closeTo(px0, 0.5),
        reason: 'A2:open 组不预跳(内容还在长,估算不可信)');
    expect(estimates(state), est0, reason: 'A2:open 组连估算都不走');
    await tester.pumpAndSettle();
    expect((tester.getRect(turnWrap()).top - before.top).abs(), lessThan(2.5),
        reason: 'A2:组头钉回原位(正常锚定),而不是整体甩走');
    expect(scrollable.position.pixels, lessThan(scrollable.position.maxScrollExtent * 0.5),
        reason: 'A2:视口绝不能被甩到最旧端(第一轮)');
    // 组已展开,证明 toggle 确实生效(store 态断言,不依赖块头是否在视口内)
    final g = work.items.value.firstWhere((r) => r.kind == 'turnGroup').group!;
    expect(work.isGroupExpanded(g), isTrue);
  });

  testWidgets('A2-3 流式增长中反复点折叠栏:视口始终不跳第一轮', (tester) async {
    await pumpApp(tester);
    for (var i = 0; i < 30; i++) {
      work.debugIngestEventForTest(userEvent(i, '历史消息 $i ' * 10, 'r$i'));
    }
    ingest(1000, 'turn/start', {'turn': 1});
    ingest(1001, 'tool/call', toolCall('c0', 'read', '{"path":"a"}'));
    ingest(1002, 'tool/result', toolResult('c0', 'read 完成'));
    await tester.pumpAndSettle();
    final scrollable = listScrollable(tester);
    final px0 = scrollable.position.pixels;

    // 模拟流式输出持续增长:反复注入正文 + 点折叠栏(每轮先回底,保证组头
    // 在视口内可点——这就是用户看到"最后一轮正在输出"的真实位置)。
    for (var i = 0; i < 3; i++) {
      work.streamingText.value = '流式增长 $i\n' * 2;
      await tester.pump(const Duration(milliseconds: 60));
      scrollable.position.jumpTo(0);
      await tester.pump();
      expect(turnWrap(), findsOneWidget, reason: '前置:组头在视口内');
      await tapGroupHead(tester);
      await tester.pump(const Duration(milliseconds: 60));
      expect(scrollable.position.pixels,
          lessThan(scrollable.position.maxScrollExtent * 0.5),
          reason: 'A2:点折叠栏不得把视口甩到最旧端(第一轮)');
      work.streamingText.value = '';
      await tester.pump(const Duration(milliseconds: 60));
    }
    expect(px0, lessThanOrEqualTo(kWorkBottomEpsilon));
  });
}
