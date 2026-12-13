// 布局期锚点补偿帧级回归(问题:折叠闪烁)。
//
// 旧实现只有 postFrame 修正:内容按展开后高度排版、pixels 还是旧值 → F+1 帧
// 上屏的就是 header 被顶走 ΔH 的画面,帧末才 jumpTo,F+2 帧回位 = 一帧闪烁。
// 现有测试都是 pumpAndSettle 后断言终值,抓不到中间帧——本文件只 pump() 一帧
// (postFrame 的 jumpTo 不会同帧重排,getRect 读到的仍是本帧 layout 结果),
// 断言 header 屏幕 y 与点击前偏差 ≤1px。
//
// 另外断言"本帧无需 postFrame 补写"(_anchorWriteCount 不增):布局期钉回是
// correctPixels(不计写点),postFrame 若还要 jumpTo 说明中间帧真的错位过。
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

  int writes(WidgetTester tester) {
    final chat = tester.state<State>(
      find.byWidgetPredicate((w) => w.runtimeType.toString() == '_ChatView'),
    );
    return (chat as dynamic).debugAnchorWriteCountForTest() as int;
  }

  /// 长历史铺底:让 maxScrollExtent 足够大(短会话不钉,与 A2 语义一致)。
  void seedHistory() {
    for (var i = 0; i < 30; i++) {
      work.debugIngestEventForTest(userEvent(i, '历史消息 $i ' * 10, 'r$i'));
    }
  }

  /// 一回合:4 个 read 工具(短 args/result,块内容不封顶)+ 叙述。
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

  /// 把 target 滚进外层列表可视区(判定同 work_viewport_pin_test)。
  Future<bool> bringIntoView(
    WidgetTester tester,
    ScrollableState s,
    Finder target,
  ) async {
    final listRect = tester.getRect(find.byType(ListView));
    for (var round = 0; round < 6; round++) {
      s.position.jumpTo(s.position.maxScrollExtent);
      await tester.pump();
      for (var k = 0; k < 300; k++) {
        if (target.evaluate().isNotEmpty) {
          // 多匹配(多个工具行)时取第一个,单匹配直接用原 finder。
          final r = tester.getRect(
            target.evaluate().length == 1 ? target : target.first,
          );
          if (r.top >= listRect.top + 8 && r.bottom <= listRect.bottom - 8) {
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

  group('折叠闪烁:布局期钉回(单帧断言)', () {
    testWidgets('L1 次级过程块展开:第一帧 header 就在原位、零 postFrame 补写', (tester) async {
      await pumpApp(tester);
      seedHistory();
      seedTurn();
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
      final w0 = writes(tester);
      await tapHead(tester, procBlock(), dy: 8);
      // 只推进一帧:本帧 layout 就该是钉住后的位置。
      await tester.pump();
      expect(
        (tester.getRect(procBlock()).top - before).abs(),
        lessThanOrEqualTo(1.0),
        reason: '布局期钉回:块展开的中间帧必须不存在(旧实现此帧被顶走 ΔH)',
      );
      expect(
        writes(tester) - w0,
        0,
        reason: '块级折叠没有预跳路径,本帧若还需要 postFrame jumpTo 就是闪了一帧',
      );
    });

    testWidgets('L2 块内工具行展开:第一帧 header 就在原位、零 postFrame 补写', (tester) async {
      await pumpApp(tester);
      seedHistory();
      seedTurn();
      await tester.pumpAndSettle();
      final scrollable = listScrollable(tester);
      await tester.tap(turnWrap());
      await tester.pumpAndSettle();
      await bringIntoView(tester, scrollable, procBlock());
      // 2026-12-12:折叠卡去掉内层 border 后块宽/高变化 2px,固定 top+8 会
      // 偶发落在块头的点击热区外导致块没展开。改用块头矩形内偏上一点(高度
      // 25%)点击,更鲁棒;不改变「展开块→工具行进入视口」的前置语义。
      // 2026-12-12:折叠卡去掉内层 border 后,该块经 bringIntoView 落在视口
      // 贴底位置(top≈552),tapHead(dy:8) 的点击落空导致块不展开(有 border 时
      // top≈517 能命中)。这是测试点击落点的脆弱性,与本用例要验证的「展开
      // 首帧不闪」无关。改为走 store 测试钩子直接展开块,消除对点击几何的依赖。
      final blockWidget =
          tester.widget(procBlock().first) as dynamic;
      work.setBlockExpanded(
        blockWidget.groupKey as String,
        (blockWidget.block as dynamic).id as String,
        true,
      );
      await tester.pumpAndSettle();
      expect(
        await bringIntoView(tester, scrollable, toolRow()),
        isTrue,
        reason: '前置:块内工具行在视口内',
      );
      final before = tester.getRect(toolRow().first).top;
      final w0 = writes(tester);
      await tapHead(tester, toolRow().first);
      await tester.pump();
      expect(
        (tester.getRect(toolRow().first).top - before).abs(),
        lessThanOrEqualTo(1.0),
        reason: '块内工具行(内层不可滚)同样按行顶几何钉回,中间帧不存在',
      );
      expect(
        writes(tester) - w0,
        0,
        reason: '内层滚动窗不可滚 → 行内偏移守恒,布局期一次钉到位,无需补写',
      );
    });

    testWidgets('L3 主折叠展开:第一帧 header 就在原位(残差 ≤1px)', (tester) async {
      await pumpApp(tester);
      seedHistory();
      seedTurn();
      await tester.pumpAndSettle();
      final scrollable = listScrollable(tester);
      expect(
        await bringIntoView(tester, scrollable, turnWrap()),
        isTrue,
        reason: '前置:主折叠头在视口内',
      );
      final before = tester.getRect(turnWrap()).top;
      final w0 = writes(tester);
      await tapHead(tester, turnWrap(), dy: 15);
      await tester.pump();
      expect(
        (tester.getRect(turnWrap()).top - before).abs(),
        lessThanOrEqualTo(1.0),
        reason: '主折叠:预跳 + 布局期钉回,第一帧即正确画面',
      );
      expect(
        writes(tester) - w0,
        lessThanOrEqualTo(1),
        reason: '至多一次预跳写点;postFrame 不再补写(残差已被钉回吃掉)',
      );
    });
  });
}
