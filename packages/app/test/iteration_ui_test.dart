// stream 组单测(界面施工员迭代批):流式跟随/冻结语义 + 行内增量渲染回归。
//
// 修复对象(诊断 stream 根因):流式行长在 reverse 列表的 offset-0 端,F1 尺寸
// 补偿在非底部模式被关掉,于是每次 50ms flush 的 ΔH 都 1:1 把用户正在读的
// 内容顶走;残留的 postFrame jumpTo 补偿还会掐断手指 drag(goIdle)。
//
// 新语义:
// - _following = 几何开关(false = 冻结:流式行渲染快照、视口零写入);
// - _bottomMode 退回只管回底按钮显隐;
// - 正文改 _StreamingRow 行内 VLB 增量渲染,50ms flush 不再重建整列表。
//
// 用例映射: S1=T5(flush 不重建整列表) / S2=T1(浏览态连续 flush) /
// S3=T2(回底解冻) / S4=T3(滑到底自动恢复) / S5=T4(end 交接不重复) /
// S6=T6(拖动不被 flush 打断) / S7=T7(冻结不破坏 loadOlder)。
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

  void ingest(int seq, String type, Map<String, dynamic> data) =>
      work.debugIngestEventForTest({'type': type, 'seq': seq, 'time': 1700000000000 + seq, 'data': data});

  Future<LensStore> pumpApp(WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final store = LensStore(await SharedPreferences.getInstance());
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (c) => MediaQuery(
          // 光标无限 repeat 动画会让 pumpAndSettle 不收敛;实现端按无障碍
          // 语义常显(同 work_interaction_test 配置)。
          data: MediaQuery.of(c).copyWith(disableAnimations: true),
          child: WorkScreen(store: store),
        ),
      ),
    ));
    return store;
  }

  /// 注入 10 条长 user 消息撑出滚动距离(与 work_interaction_test 同款)。
  void injectScrollableContent() {
    for (var i = 0; i < 10; i++) {
      work.debugIngestEventForTest(userEvent(i, '这是一条比较长的用户消息用来撑出滚动距离 $i ' * 2, 'r$i'));
    }
    ingest(100, 'turn/start', {'turn': 1});
    ingest(101, 'tool/call', {'callId': 'c1', 'name': 'grep', 'arguments': '{"pattern":"x"}'});
    ingest(102, 'tool/result', {
      'callId': 'c1',
      'message': {
        'content': [
          {'type': 'text', 'text': 'grep 完成'}
        ]
      }
    });
    ingest(103, 'assistant/message', {
      'message': {
        'content': [
          {'type': 'text', 'text': '中间叙述一行'}
        ]
      }
    });
    ingest(104, 'turn/end', {'turn': 1, 'reason': {'kind': 'completed'}});
  }

  State chatState(WidgetTester tester) =>
      tester.state<State>(find.byWidgetPredicate((w) => w.runtimeType.toString() == '_ChatView'));

  bool following(WidgetTester tester) => (chatState(tester) as dynamic).debugFollowingForTest() as bool;
  int listBuilds(WidgetTester tester) => (chatState(tester) as dynamic).debugListBuildsForTest() as int;

  Finder streamingRow() => find.byWidgetPredicate((w) => w.runtimeType.toString() == '_StreamingRow');

  Future<ScrollableState> pumpScrollable(WidgetTester tester) async {
    await pumpApp(tester);
    work.subscribe('S');
    await tester.pump();
    injectScrollableContent();
    await tester.pumpAndSettle();
    return tester.state<ScrollableState>(
        find.descendant(of: find.byType(ListView), matching: find.byType(Scrollable)).first);
  }

  /// 一次 50ms flush(store 的真实节奏:_flushStreamBuffer 追加正文)。
  Future<void> flush(WidgetTester tester, String delta) async {
    work.streamingText.value = '${work.streamingText.value}$delta';
    await tester.pump(const Duration(milliseconds: 60));
  }

  testWidgets('S1=T5 50ms flush 不触发整列表重建(只重建流式行内部)', (tester) async {
    await pumpScrollable(tester);
    work.streamingText.value = '增量渲染正文第一行\n';
    await tester.pumpAndSettle();
    final builds0 = listBuilds(tester);
    for (var i = 0; i < 5; i++) {
      await flush(tester, '追加第 $i 行\n');
    }
    await tester.pumpAndSettle();
    expect(listBuilds(tester), builds0,
        reason: 'stream P1:内层不再监听 streamingText——flush 只在 _StreamingRow 内部 VLB 重建');
  });

  testWidgets('S2=T1 浏览态连续 5 次 flush:视口与流式行位置都不动(冻结)', (tester) async {
    final scrollable = await pumpScrollable(tester);
    work.streamingText.value = '冻结前正文\n' * 4;
    await tester.pumpAndSettle();
    // 拖出底部 → 退出跟随(快照 = 拖出那一刻的 live)。距离取 30:大于
    // kWorkBottomEpsilon(2.0) 足以退出贴底,又小于流式行快照高——冻结后
    // 流式行(builder index 0)仍部分落在视口内;160 这类大距离会把行完全
    // 滚出视口,ListView.builder 不为不可见 index 构建,streamingRow() 将
    // 找不到任何 widget(following=false 由 dragDetails 驱动,与距离无关,
    // 见 work_screen _onScrollNotification 的 D2 注释)。
    await tester.drag(find.byType(ListView), const Offset(0, 30));
    await tester.pumpAndSettle();
    expect(following(tester), isFalse, reason: 'stream:拖出底部即冻结');
    final px0 = scrollable.position.pixels;
    final top0 = tester.getRect(streamingRow()).top;
    for (var i = 0; i < 5; i++) {
      await flush(tester, '冻结期新增行 $i\n');
    }
    await tester.pumpAndSettle();
    expect(scrollable.position.pixels, px0, reason: 'stream P2:冻结期视口零写入');
    expect(tester.getRect(streamingRow()).top, moreOrLessEquals(top0, epsilon: 0.5),
        reason: 'stream P2:冻结期流式行不增高(只有快照)');
    expect(find.textContaining('冻结期新增行 4'), findsNothing,
        reason: 'stream:冻结态不订阅 live,新内容不上屏');
  });

  testWidgets('S3=T2 点回到底部 → 解冻并透出冻结期新增文本', (tester) async {
    final scrollable = await pumpScrollable(tester);
    work.streamingText.value = '冻结前正文\n' * 4;
    await tester.pumpAndSettle();
    await tester.drag(find.byType(ListView), const Offset(0, 160));
    await tester.pumpAndSettle();
    await flush(tester, '冻结期新增行 A\n');
    expect(following(tester), isFalse);
    expect(find.textContaining('冻结期新增行 A'), findsNothing);
    await tester.tap(find.byIcon(Icons.arrow_downward));
    await tester.pumpAndSettle();
    expect(scrollable.position.pixels, lessThanOrEqualTo(kWorkBottomEpsilon),
        reason: 'C3:animateTo(0) 贴底');
    expect(following(tester), isTrue, reason: 'stream:动画到位且贴底才解冻');
    expect(find.textContaining('冻结期新增行 A'), findsWidgets,
        reason: 'stream:解冻后 live 文本立即透出(不再"看不出在跑")');
  });

  testWidgets('S4=T3 手指滑回底部(ScrollEnd 停底)自动恢复跟随', (tester) async {
    final scrollable = await pumpScrollable(tester);
    work.streamingText.value = '冻结前正文\n' * 4;
    await tester.pumpAndSettle();
    await tester.drag(find.byType(ListView), const Offset(0, 160));
    await tester.pumpAndSettle();
    expect(following(tester), isFalse);
    // reverse 列表:向上拖(dy<0)= 向最新端,越过后贴底
    await tester.drag(find.byType(ListView), const Offset(0, -500));
    await tester.pumpAndSettle();
    expect(scrollable.position.pixels, lessThanOrEqualTo(kWorkBottomEpsilon));
    expect(following(tester), isTrue, reason: 'stream:拖动/ScrollEnd 贴底是显式动作,安全解冻');
    await flush(tester, '解冻后的追加行\n');
    await tester.pumpAndSettle();
    expect(scrollable.position.pixels, lessThanOrEqualTo(kWorkBottomEpsilon), reason: '贴底 reverse 天然跟随');
    expect(find.textContaining('解冻后的追加行'), findsWidgets);
  });

  testWidgets('S5=T4 end 交接:流式行消失且与 durable 答案不重复', (tester) async {
    await pumpScrollable(tester);
    ingest(300, 'assistant/message', {
      'message': {
        'role': 'assistant',
        'content': [
          {'type': 'text', 'text': '交接答案唯一文本'}
        ]
      }
    });
    await tester.pumpAndSettle();
    expect(find.textContaining('交接答案唯一文本'), findsOneWidget, reason: 'durable 答案行在组外');
    // 流式行与 durable 行同文本并存(交接窗口)
    work.streamingText.value = '交接答案唯一文本';
    await tester.pump(const Duration(milliseconds: 60));
    expect(find.textContaining('交接答案唯一文本'), findsNWidgets(2), reason: '前置:流式行 + durable 行同文本');
    // end:streamingText 清空 → 流式行消失,不残留重复
    work.agentRunning.value = false;
    work.streamingText.value = '';
    await tester.pumpAndSettle();
    expect(streamingRow(), findsNothing, reason: 'stream:交接后流式行随 live 清空消失');
    expect(find.textContaining('交接答案唯一文本'), findsOneWidget, reason: '不重复渲染答案');
  });

  testWidgets('S6=T6 拖动不被 flush 打断:每步位移单调且无整行高跳变', (tester) async {
    final scrollable = await pumpScrollable(tester);
    work.streamingText.value = '拖动中正文\n' * 4;
    await tester.pumpAndSettle();
    final g = await tester.startGesture(tester.getCenter(find.byType(ListView)));
    await tester.pump();
    // 第一段 move 是手势认领步(超 slop 触发 drag 认领,该 delta 不落到滚动
    // 位置,实测 pixels 仍为 0);第二段 move 起才真正驱动滚动。前置断言必须
    // 在认领步之后、滚动步落地后再读 pixels。
    await g.moveBy(const Offset(0, 40)); // 认领步
    await tester.pump(const Duration(milliseconds: 16));
    await g.moveBy(const Offset(0, 40)); // reverse:+dy = 向旧端(滚动步)
    await tester.pump(const Duration(milliseconds: 16));
    var last = scrollable.position.pixels;
    expect(last, greaterThan(kWorkBottomEpsilon), reason: '前置:拖动已离开底部');
    for (var i = 0; i < 4; i++) {
      await flush(tester, '拖动中追加行 $i\n');
      await g.moveBy(const Offset(0, 40));
      await tester.pump(const Duration(milliseconds: 16));
      final cur = scrollable.position.pixels;
      expect(cur, greaterThanOrEqualTo(last - 0.5), reason: 'flush 不得把视口往回拽(goIdle 掐断 drag 的旧病)');
      expect(cur - last, lessThanOrEqualTo(60), reason: 'flush 不得注入整行高跳变(补偿只在跟随态写视口)');
      last = cur;
    }
    await g.up();
    await tester.pumpAndSettle();
  });

  testWidgets('S8=T4b 冻结态 end:live 清空即清快照,流式行消失且不与 durable 答案重复', (tester) async {
    final scrollable = await pumpScrollable(tester);
    work.streamingText.value = '冻结前正文\n' * 3;
    await tester.pumpAndSettle();
    expect(streamingRow(), findsOneWidget);
    await tester.drag(find.byType(ListView), const Offset(0, 160));
    await tester.pumpAndSettle();
    expect(following(tester), isFalse, reason: '前置:浏览冻结');
    await flush(tester, '冻结期正文\n');
    // 不能用 jumpTo(0)/贴近底部(<epsilon)回原位:贴底 ScrollEnd 会走恢复分支
    // 解冻(规格 stream 4b,行为正确)。用「轻微离开底部」的位移把流式行留在
    // 视口内观察快照。
    scrollable.position.jumpTo(30.0);
    await tester.pumpAndSettle();
    expect(streamingRow(), findsOneWidget, reason: '前置:冻结期流式行以快照存在');
    expect(find.textContaining('冻结前正文'), findsWidgets, reason: '冻结行渲染快照');
    expect(find.textContaining('冻结期正文'), findsNothing, reason: '冻结期 live 增量不上屏');
    expect((chatState(tester) as dynamic).debugHeightsForTest() as Map<String, double>,
        contains('__streaming__'), reason: '前置:冻结行高度进了 rail 高度缓存');
    // 回合结束:durable 答案行落地 + live 文本清空(store end/tail 交接)
    ingest(300, 'assistant/message', {
      'message': {
        'role': 'assistant',
        'content': [
          {'type': 'text', 'text': '冻结期最终答案'}
        ]
      }
    });
    await tester.pumpAndSettle();
    work.agentRunning.value = false;
    work.streamingText.value = '';
    await tester.pumpAndSettle();
    expect(streamingRow(), findsNothing, reason: 'review:live 清空即清冻结快照——流式行随 end 消失');
    expect(find.textContaining('冻结前正文'), findsNothing, reason: '冻结快照随 live 清空一并作废,不与 durable 行同文本常驻');
    expect(find.textContaining('冻结期正文'), findsNothing);
    expect(find.textContaining('冻结期最终答案'), findsOneWidget, reason: 'durable 答案唯一,不重复渲染');
    expect((chatState(tester) as dynamic).debugHeightsForTest() as Map<String, double>,
        isNot(contains('__streaming__')), reason: 'review:行消失后 rail 高度缓存不再计入已结束的冻结行');
  });

  testWidgets('S7=T7 冻结不破坏 loadOlder:最旧端 ScrollEnd 仍触发历史请求', (tester) async {
    final scrollable = await pumpScrollable(tester);
    work.streamingText.value = '冻结正文\n' * 4;
    await tester.pumpAndSettle();
    await tester.drag(find.byType(ListView), const Offset(0, 160));
    await tester.pumpAndSettle();
    expect(following(tester), isFalse);
    work.hasMoreHistory = true;
    final frames = <Map<String, dynamic>>[];
    work.sendSinkForTest = (frame) {
      frames.add(frame);
      if (frame['type'] == 'history_page') {
        work.feedFrameForTest({
          'type': 'work_ack',
          'reqId': frame['reqId'],
          'ok': true,
          'hasMore': true,
          'data': {'events': const <Map<String, dynamic>>[]},
        });
      }
    };
    for (var i = 0; i < 8 && scrollable.position.maxScrollExtent - scrollable.position.pixels > 80; i++) {
      await tester.drag(find.byType(ListView), const Offset(0, 600));
      await tester.pumpAndSettle();
    }
    int historyReqs() => frames.where((f) => f['type'] == 'history_page').length;
    expect(historyReqs(), greaterThanOrEqualTo(1), reason: 'stream:冻结只关视口写入,不拦用户滚动驱动的 loadOlder');
    work.sendSinkForTest = null;
  });
}
