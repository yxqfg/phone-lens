// 需求4返修:过程输出常驻预览(_WorkTailMarquee)+ 尾部截断纯函数。
//
// 新语义(2026-12-11 二次调整):正文在主对话流逐字流式显示(_StreamingRow 真实
// 高度);两行小框不再挂屏幕底部浮层,而是作为「正在执行」回合折叠组
// (turnGroup,endReason == null)的下一栏,随列表滚动。思考 delta / 工具调用
// 摘要行 / tool/call 之后的次级输出文本进 store.processTail,直到正文开始输出
// 才清空关框;回合定稿后组行本身不再渲染小框(即使 processTail 残留非空)。
// 小框永远实时订阅 live(浏览态冻结只作用于列表内流式行)。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lens_mate/core/api.dart' show LensStore;
import 'package:lens_mate/features/work/work_screen.dart';
import 'package:lens_mate/features/work/work_store.dart';

void main() {
  final work = WorkStore.instance;
  const marqueeKey = ValueKey('work-tail-marquee');

  tearDown(() {
    work.sendSinkForTest = null;
    work.streamingText.value = '';
    work.streamingReasoning.value = '';
    work.processTail.value = '';
    work.agentRunning.value = false;
    work.detach();
  });

  Finder marquee() => find.byKey(marqueeKey);

  /// 回合折叠组(私有 widget,测试按 runtimeType 抓)。
  Finder turnGroupRow() => find.byWidgetPredicate(
        (w) => w.runtimeType.toString() == '_TurnGroupRow',
      );

  /// 列表行壳(小框与组行同处一个 _MeasuredRow,行高断言用)。
  Finder measuredRow() => find.byWidgetPredicate(
        (w) => w.runtimeType.toString() == '_MeasuredRow',
      );

  /// 小框内部的纯文本(不是 markdown)。
  Text marqueeText(WidgetTester tester) => tester.widget<Text>(
        find.descendant(of: marquee(), matching: find.byType(Text)).first,
      );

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
      work.debugIngestEventForTest(
        {'type': type, 'seq': seq, 'time': 1700000000000 + seq, 'data': data},
      );

  /// 建一个「执行中」的回合折叠组(durable turn/start,不发 turn/end)。
  void startRunningGroup({int turn = 1, int seq = 100}) =>
      ingest(seq, 'turn/start', {'turn': turn});

  /// 驱一个 stream_frame 到 store(与 socket 路径同款分发)。
  void streamFrame(Map<String, dynamic> frame) => work.feedFrameForTest({
        'type': 'stream_frame',
        'sessionId': 'S',
        'frame': frame,
      });

  Future<LensStore> pumpApp(WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final store = LensStore(await SharedPreferences.getInstance());
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (c) => MediaQuery(
          // 光标/滚动动画不参与;同 iteration_ui_test 的 pumpAndSettle 收敛口。
          data: MediaQuery.of(c).copyWith(disableAnimations: true),
          child: WorkScreen(store: store),
        ),
      ),
    ));
    return store;
  }

  /// 注入 10 条长 user 消息撑出滚动距离(拖出底部进入浏览态)。
  void injectScrollableContent() {
    for (var i = 0; i < 10; i++) {
      work.debugIngestEventForTest(
        userEvent(i, '这是一条比较长的用户消息用来撑出滚动距离 $i ' * 2, 'r$i'),
      );
    }
    ingest(100, 'turn/start', {'turn': 1});
    ingest(101, 'assistant/message', {
      'message': {
        'content': [
          {'type': 'text', 'text': '中间叙述一行'}
        ]
      }
    });
    ingest(104, 'turn/end', {
      'turn': 1,
      'reason': {'kind': 'completed'}
    });
  }

  /// 长对话 + 列表底部一个「执行中」组(过程框只会挂在它下面)。
  Future<ScrollableState> pumpScrollable(WidgetTester tester) async {
    await pumpApp(tester);
    work.subscribe('S');
    await tester.pump();
    injectScrollableContent();
    await tester.pumpAndSettle();
    streamFrame({'type': 'start', 'turn': 2, 'step': 1});
    await tester.pumpAndSettle();
    expect(find.text('执行中…'), findsOneWidget,
        reason: '前置:列表底部有正在执行的回合组');
    return tester.state<ScrollableState>(
      find
          .descendant(of: find.byType(ListView), matching: find.byType(Scrollable))
          .first,
    );
  }

  group('workTailPreviewText', () {
    test('短文本原样返回', () {
      expect(workTailPreviewText('abc'), 'abc');
      expect(workTailPreviewText(''), '');
    });

    test('长文本只保留尾部 maxChars 个字符', () {
      final text = '${'头' * 50}${'x' * 3000}${'尾' * 50}';
      final preview = workTailPreviewText(text);
      expect(preview.characters.length, 1200);
      expect(preview.startsWith('头'), isFalse, reason: '头部必须被截掉');
      expect(preview.endsWith('尾' * 50), isTrue, reason: '尾部最新内容必须保留');
      expect(text.endsWith(preview), isTrue, reason: '截断必须是原文的连续后缀');
    });

    test('代理对(emoji)不会被拦腰截断', () {
      final text = '🎉' * 3000; // 每个 emoji 是 2 个 UTF-16 code unit
      final preview = workTailPreviewText(text, maxChars: 10);
      expect(preview, '🎉' * 10);
      // 无孤立代理项(长度必须是偶数,且可正常重新编码)
      expect(preview.length, 20);
    });

    test('maxChars <= 0 返回空串', () {
      expect(workTailPreviewText('abc', maxChars: 0), '');
      expect(workTailPreviewText('abc', maxChars: -1), '');
    });
  });

  testWidgets('执行中组 + processTail 非空 → 小框在列表内、组行下方两行', (tester) async {
    await pumpApp(tester);
    work.subscribe('S');
    await tester.pump();

    startRunningGroup();
    await tester.pump();
    expect(find.text('执行中…'), findsOneWidget, reason: '前置:执行中组已渲染');
    expect(marquee(), findsNothing, reason: '尚无过程输出 → 小框零高不渲染');

    final full = '${'HEAD_MARKER' * 30}${'过程内容 ' * 400}TAIL_MARKER';
    work.processTail.value = full;
    await tester.pump();

    expect(marquee(), findsOneWidget, reason: '执行中组有过程输出就必须出现预览框');
    expect(
      find.descendant(of: find.byType(ListView), matching: marquee()),
      findsOneWidget,
      reason: '小框是对话流内容,必须挂在列表里(不再是屏幕底部浮层)',
    );
    final shown = marqueeText(tester).data!;
    expect(shown, workTailPreviewText(full), reason: '只渲染截断后的尾部文本');
    expect(shown.contains('TAIL_MARKER'), isTrue, reason: '最新一行必须可见');
    expect(shown.contains('HEAD_MARKER'), isFalse, reason: '远古头部不进小框');

    // 位置:紧跟执行中组下方(同一行内的第二栏)。
    final groupRect = tester.getRect(turnGroupRow());
    final boxRect = tester.getRect(marquee());
    expect(boxRect.top, greaterThanOrEqualTo(groupRect.bottom - 0.5),
        reason: '小框必须在执行中组的下方');
    expect(boxRect.top - groupRect.bottom, lessThanOrEqualTo(8),
        reason: '小框紧跟组行,不能隔开');
    final headRect = tester.getRect(find.text('执行中…'));
    expect(headRect.bottom, lessThanOrEqualTo(boxRect.top + 0.5),
        reason: '组头文案在小框之上');

    // 固定两行高度:2 * 12 * 1.4 + 12 padding + 顶部 4 外边距 = 两行小框。
    final lineH = MediaQuery.textScalerOf(tester.element(marquee())).scale(12) * 1.4;
    final h = tester.getSize(marquee()).height;
    expect(h, moreOrLessEquals(lineH * 2 + 12 + 4, epsilon: 0.6),
        reason: '高度必须固定为两行(不随过程输出增长)');

    // 贴底跟随:框高固定,后续过程增量只换文字,不移动框/不抖动列表。
    final beforeDelta = tester.getRect(marquee());
    work.processTail.value = '$full\n又追加一行过程输出';
    await tester.pump();
    expect(tester.getRect(marquee()).top - beforeDelta.top, lessThan(0.5),
        reason: '过程增量不得改变框高或视口位置');
    expect(marqueeText(tester).data!.contains('又追加一行过程输出'), isTrue,
        reason: '增量内容实时进框');
  });

  testWidgets('processTail 为空 → 小框消失且不占空间', (tester) async {
    await pumpApp(tester);
    work.subscribe('S');
    await tester.pump();

    startRunningGroup();
    await tester.pump();
    expect(find.text('执行中…'), findsOneWidget);
    expect(marquee(), findsNothing, reason: '无过程输出时完全不渲染(零高)');
    final baseH = tester.getSize(measuredRow()).height;

    work.processTail.value = '→ grep · x';
    await tester.pump();
    expect(marquee(), findsOneWidget);
    final boxH = tester.getSize(marquee()).height;
    expect(tester.getSize(measuredRow()).height - baseH,
        moreOrLessEquals(boxH, epsilon: 0.6),
        reason: '小框只以自身固定高度占位');

    work.processTail.value = '';
    await tester.pump();
    expect(marquee(), findsNothing, reason: '过程输出清空后小框必须消失');
    expect(tester.getSize(measuredRow()).height, moreOrLessEquals(baseH, epsilon: 0.6),
        reason: '清空后行高回到组行基线(零高,不占空间)');
    expect(find.text('执行中…'), findsOneWidget, reason: '组行本身仍然在');
  });

  testWidgets('长文本(>1200)截断不抛,只渲染尾部', (tester) async {
    await pumpApp(tester);
    work.subscribe('S');
    await tester.pump();

    startRunningGroup();
    await tester.pump();
    work.processTail.value = 'x' * 8000;
    await tester.pump();
    expect(tester.takeException(), isNull, reason: '超长文本截断不得抛异常');
    expect(marquee(), findsOneWidget);
    expect(marqueeText(tester).data!.length, 1200);
  });

  testWidgets('已完成的回合组即使 processTail 非空也不渲染小框', (tester) async {
    await pumpApp(tester);
    work.subscribe('S');
    await tester.pump();

    injectScrollableContent();
    await tester.pumpAndSettle();
    expect(find.textContaining('已完成，用时'), findsOneWidget,
        reason: '前置:turn/end 已完成组已渲染');
    expect(find.text('执行中…'), findsNothing);

    work.processTail.value = '不该显示的过程残留';
    await tester.pump();
    expect(marquee(), findsNothing,
        reason: '回合定稿后组行不再挂小框(不靠 processTail 是否清空)');
  });

  testWidgets('浏览态(拖出底部)仍实时订阅 live', (tester) async {
    await pumpScrollable(tester);
    work.processTail.value = '浏览中的过程预览\n' * 40;
    await tester.pumpAndSettle();
    expect(marquee(), findsOneWidget);
    expect(
      find.descendant(of: find.byType(ListView), matching: marquee()),
      findsOneWidget,
      reason: '小框随组行留在列表流内',
    );

    // 拖出底部 → _setFollowing(false):仅冻结列表内流式行,小框不受影响。
    await tester.drag(find.byType(ListView), const Offset(0, 30));
    await tester.pumpAndSettle();
    expect(marquee(), findsOneWidget);

    // 浏览态新增的 live 过程必须实时进框。
    work.processTail.value = '${work.processTail.value}浏览期新增过程';
    await tester.pump(const Duration(milliseconds: 60));
    await tester.pumpAndSettle();

    final shown = marqueeText(tester).data!;
    expect(shown.contains('浏览中的过程预览'), isTrue, reason: '既有过程内容保留');
    expect(shown.contains('浏览期新增过程'), isTrue,
        reason: '浏览态仍实时订阅 live,新内容必须出现在框里');
  });

  testWidgets('浏览态 live 清空(正文开始/回合结束) → 小框消失', (tester) async {
    await pumpScrollable(tester);
    work.processTail.value = '浏览中的过程预览\n' * 4;
    await tester.pumpAndSettle();
    await tester.drag(find.byType(ListView), const Offset(0, 30));
    await tester.pumpAndSettle();
    expect(marquee(), findsOneWidget, reason: '前置:浏览态小框仍在');

    work.processTail.value = '';
    await tester.pumpAndSettle();
    expect(marquee(), findsNothing, reason: 'live 清空 = 正文开始/回合结束,小框消失');
  });

  testWidgets('正文开始流式 → processTail 清空关框;正文恢复进列表流式行', (tester) async {
    await pumpApp(tester);
    work.subscribe('S');
    await tester.pump();

    // 先出思考:执行中组 + 过程框出现。
    streamFrame({'type': 'start', 'turn': 1, 'step': 3});
    streamFrame({
      'type': 'chunk',
      'chunk': {'type': 'reasoning-delta', 'text': '先思考一下'}
    });
    await tester.pump(const Duration(milliseconds: 60));
    await tester.pump();
    expect(work.processTail.value, contains('先思考一下'));
    expect(marquee(), findsOneWidget, reason: '思考流入 → 过程预览框出现');
    expect(
      find.descendant(of: find.byType(ListView), matching: marquee()),
      findsOneWidget,
      reason: '小框挂在执行中组行内,随列表滚动',
    );
    final groupRect = tester.getRect(turnGroupRow());
    final boxRect = tester.getRect(marquee());
    expect(boxRect.top, greaterThanOrEqualTo(groupRect.bottom - 0.5),
        reason: '正文开始前小框在组行下方');

    // 正文开始:清空过程框,正文进 streamingText(主对话流逐字流式)。
    streamFrame({'type': 'chunk', 'chunk': '正文开始输出'});
    await tester.pump(const Duration(milliseconds: 60));
    await tester.pump();
    expect(work.processTail.value, isEmpty, reason: '正文开始 → 过程预览清空(自动关框)');
    expect(work.streamingText.value, contains('正文开始输出'));
    expect(marquee(), findsNothing, reason: '关框后两行小框消失');
    expect(find.text('执行中…'), findsOneWidget, reason: '回合仍在执行,组行保留');
    expect(find.byType(ListView), findsOneWidget);
  });

  testWidgets('live tool/call → 工具摘要行进框;工具后的文本进框且不进正文', (tester) async {
    await pumpApp(tester);
    work.subscribe('S');
    await tester.pump();

    streamFrame({'type': 'start', 'turn': 1, 'step': 3});
    streamFrame({'type': 'chunk', 'chunk': '工具前的正文'});
    await tester.pump(const Duration(milliseconds: 60));
    await tester.pump();
    expect(work.streamingText.value, contains('工具前的正文'));
    expect(marquee(), findsNothing, reason: '前置:正文在流,过程框已关');

    // live tool/call(seq=-1)→ 摘要行追加进过程框;正文搬进次级输出块。
    work.debugIngestEventForTest({
      'type': 'tool/call',
      'data': {
        'callId': 'c1',
        'name': 'grep',
        'arguments': '{"pattern":"x"}',
        'turn': 1,
        'step': 3,
      },
    });
    await tester.pump();
    await tester.pump();
    expect(work.processTail.value, contains('→ grep'));
    expect(marquee(), findsOneWidget, reason: '工具调用摘要行让过程框重新出现');
    expect(
      find.descendant(of: find.byType(ListView), matching: marquee()),
      findsOneWidget,
      reason: '工具摘要小框在列表内、执行中组下方',
    );
    expect(work.streamingText.value, isEmpty,
        reason: 'store 把正文搬进次级输出块(streamingText 清空)');

    // 工具之后继续输出的文本属于次级输出 → 进过程框,不进正文。
    streamFrame({'type': 'chunk', 'chunk': '工具后的次级输出'});
    await tester.pump(const Duration(milliseconds: 60));
    await tester.pump();
    expect(work.processTail.value, contains('工具后的次级输出'));
    expect(work.streamingText.value, isEmpty, reason: '工具后文本不进主输出正文');
    expect(marquee(), findsOneWidget);
  });

  testWidgets('session_state running:false → 过程预览清空', (tester) async {
    await pumpApp(tester);
    work.subscribe('S');
    await tester.pump();

    streamFrame({'type': 'start', 'turn': 1, 'step': 3});
    streamFrame({
      'type': 'chunk',
      'chunk': {'type': 'reasoning-delta', 'text': '回合中的思考'}
    });
    await tester.pump(const Duration(milliseconds: 60));
    await tester.pump();
    expect(marquee(), findsOneWidget);

    work.feedFrameForTest({
      'type': 'session_state',
      'sessionId': 'S',
      'running': false,
      'status': 'completed',
    });
    await tester.pump();
    expect(work.processTail.value, isEmpty, reason: '回合定稿 → 过程预览清空');
    expect(marquee(), findsNothing);
  });

  testWidgets('同 turn 第二次 start 保留过程预览;turn 变化 start 清空', (tester) async {
    await pumpApp(tester);
    work.subscribe('S');
    await tester.pump();

    streamFrame({'type': 'start', 'turn': 1, 'step': 1});
    streamFrame({
      'type': 'chunk',
      'chunk': {'type': 'reasoning-delta', 'text': '第一段思考'}
    });
    await tester.pump(const Duration(milliseconds: 60));
    await tester.pump();
    expect(work.processTail.value, contains('第一段思考'));
    expect(marquee(), findsOneWidget, reason: '第一段思考 → 组下方小框出现');

    // 同 turn 多 step:第二次 start 不清空(过程预览常驻)。
    streamFrame({'type': 'start', 'turn': 1, 'step': 2});
    await tester.pump();
    expect(work.processTail.value, contains('第一段思考'),
        reason: '同 turn 多 step 不清空过程预览');
    expect(marquee(), findsOneWidget, reason: '同 turn 新 step 仍挂在组下方');

    // 新 turn:清空。
    streamFrame({'type': 'start', 'turn': 2, 'step': 1});
    await tester.pump();
    expect(work.processTail.value, isEmpty, reason: 'turn 变化 → 过程预览清空');
    expect(marquee(), findsNothing, reason: '清空后新 turn 的组下方没有小框');
  });
}
