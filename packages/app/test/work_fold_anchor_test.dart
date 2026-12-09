// fold 组单测(界面施工员迭代批):展开首帧残差(抖动根因)+ 单次写点 + 缓存指纹。
//
// 修复对象(诊断 fold 根因):展开向的预补偿 H_est 是纯估算,且被「展开前」
// maxScrollExtent 单向截断 → 第一帧必然带 |H_real−H_est|(短会话被整段 clamp
// 时残差 = 整段 H)上屏,postFrame 再补 = 一帧错位 + 一帧回弹;收起向命中
// 缓存所以不抖。本批:展开向也吃缓存(带内容指纹)、估算吃真实生效样式、
// 预补偿上界按内容估计放开、postFrame 单次写点(1px 死区)。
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

  group('fold 纯函数', () {
    test('F1 workAnchoredPreCompUpper:展开向按内容估计放开上界;收起向维持旧 max', () {
      // 短会话「仍不足视口」:内容 300 + 展开 200 < 视口 600 → 上界 0(预跳跳过)。
      expect(
        workAnchoredPreCompUpper(
          expanding: true,
          maxScrollExtent: 0,
          hEst: 200,
          estimatedContentHeight: 300,
          viewportDimension: 600,
        ),
        0.0,
        reason: 'contentAfter = 300+200−600 = −100 → max(0,−100)=0 → 预跳无落点(调用方显式跳过)',
      );
      // 短会话:展开前内容 500 + 展开 200 < 视口 600 → 上界仍是 max(0, 100)=100
      expect(
        workAnchoredPreCompUpper(
          expanding: true,
          maxScrollExtent: 0,
          hEst: 200,
          estimatedContentHeight: 500,
          viewportDimension: 600,
        ),
        100.0,
        reason: '展开后内容 700 > 视口 600 → 可滚 100(旧实现 clamp 到 0,预补偿整段作废)',
      );
      // 可滚会话:内容 5000 + 展开 200 − 视口 600 = 4600 > 旧 max 1000
      expect(
        workAnchoredPreCompUpper(
          expanding: true,
          maxScrollExtent: 1000,
          hEst: 200,
          estimatedContentHeight: 5000,
          viewportDimension: 600,
        ),
        4600.0,
        reason: '展开后新 max 估计 = 内容 + ΔH − 视口;旧 max 只作下限',
      );
      // 旧 max 更大(内容估计失真)→ 取旧 max
      expect(
        workAnchoredPreCompUpper(
          expanding: true,
          maxScrollExtent: 9000,
          hEst: 200,
          estimatedContentHeight: 5000,
          viewportDimension: 600,
        ),
        9000.0,
      );
      // 收起向:上界 = 展开前 max(单调不增,旧语义不回退)
      expect(
        workAnchoredPreCompUpper(
          expanding: false,
          maxScrollExtent: 1234,
          hEst: 500,
          estimatedContentHeight: 9000,
          viewportDimension: 600,
        ),
        1234.0,
      );
    });

    test('F2 workAnchorNeedsCorrection:1px 死区内不写点', () {
      expect(workAnchorNeedsCorrection(p2: 100.0, pixels: 100.4), isFalse);
      expect(workAnchorNeedsCorrection(p2: 100.0, pixels: 99.4), isFalse);
      expect(workAnchorNeedsCorrection(p2: 100.0, pixels: 101.2), isTrue);
      expect(workAnchorNeedsCorrection(p2: 100.0, pixels: 98.9), isTrue);
      expect(workAnchorNeedsCorrection(p2: 100.0, pixels: 100.5, deadZone: 0.4), isTrue,
          reason: '死区可配(默认 1.0)');
    });

    test('F3 workToolRowCollapsedHeight = 2 + 14 + max(15, 名称行高, 状态行高)', () {
      // 与 TextPainter 同参直排对照:公式只做 max,不含任何常数近似
      double painted(String text, TextStyle style) {
        final tp = TextPainter(
          text: TextSpan(text: text, style: style),
          textDirection: TextDirection.ltr,
          maxLines: 1,
          textScaler: TextScaler.noScaling,
        )..layout(minWidth: 0, maxWidth: 10000);
        final h = tp.height;
        tp.dispose();
        return h;
      }

      // 真实生效样式:M3 bodyMedium height 1.43 合入后单行高 ≈ fontSize×1.43
      final nameStyle = const TextStyle(fontSize: 13, fontFamily: 'monospace', height: 1.43);
      final stateStyle = const TextStyle(fontSize: 11, height: 1.43);
      final h = workToolRowCollapsedHeight(
        toolName: 'grep',
        stateLabel: '完成',
        nameStyle: nameStyle,
        stateStyle: stateStyle,
        textScaler: TextScaler.noScaling,
      );
      final expected = 2.0 + 14.0 + (painted('grep', nameStyle) > painted('完成', stateStyle) ? painted('grep', nameStyle) : painted('完成', stateStyle));
      expect(h, closeTo(expected, 0.01), reason: '2(margin)+14(padding)+max(icon 15, 行高)');
      expect(h, greaterThan(kWorkToolRowCollapsedEst), reason: '旧常数 30 系统性少算(组内行从不被 _MeasuredRow 测量)');
      // 无 height(旧 const 样式)时明显更矮 → 证明 merge 进来的 height 生效
      final plain = workToolRowCollapsedHeight(
        toolName: 'grep',
        stateLabel: '完成',
        nameStyle: const TextStyle(fontSize: 13, fontFamily: 'monospace'),
        stateStyle: const TextStyle(fontSize: 11),
        textScaler: TextScaler.noScaling,
      );
      expect(plain!, lessThan(h!), reason: '真实样式(height 1.43)比裸样式高');
    });

    test('F4 SelectableText 排版宽补偿常量 = 3.0(caret 1 + cursor 2)', () {
      expect(kWorkSelectableTextCaretMargin, 3.0);
    });
  });

  group('fold 端到端(widget)', () {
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

    void injectScrollableContent() {
      for (var i = 0; i < 10; i++) {
        work.debugIngestEventForTest(userEvent(i, '这是一条比较长的用户消息用来撑出滚动距离 $i ' * 2, 'r$i'));
      }
      ingest(100, 'turn/start', {'turn': 1});
      ingest(101, 'tool/call', toolCall('c1', 'grep', '{"pattern":"x"}'));
      ingest(102, 'tool/result', toolResult('c1', 'grep 完成'));
      ingest(103, 'assistant/message', note('中间叙述一行'));
      ingest(104, 'turn/end', {'turn': 1, 'reason': {'kind': 'completed'}});
    }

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

    ScrollableState listScrollable(WidgetTester tester) => tester.state<ScrollableState>(
        find.descendant(of: find.byType(ListView), matching: find.byType(Scrollable)).first);

    State chatState(WidgetTester tester) =>
        tester.state<State>(find.byWidgetPredicate((w) => w.runtimeType.toString() == '_ChatView'));

    Map<String, double> expandCache(State chat) =>
        Map<String, double>.of((chat as dynamic).debugExpandCacheForTest() as Map<String, double>);
    int writes(State chat) => (chat as dynamic).debugAnchorWriteCountForTest() as int;
    int estimates(State chat) => (chat as dynamic).debugEstimateCallsForTest() as int;

    Finder turnWrap() => find.byWidgetPredicate((w) => w.runtimeType.toString() == '_TurnGroupRow');

    Future<void> tapGroupHead(WidgetTester tester, Finder wrap) async {
      final r = tester.getRect(wrap);
      await tester.tapAt(Offset(r.left + r.width / 2, r.top + 15));
    }

    testWidgets('F5 贴底展开:首帧残差 ≤1px、一次 tap 写点 ≤2、二次展开 0 次估算', (tester) async {
      await pumpApp(tester);
      injectScrollableContent();
      await tester.pumpAndSettle();
      final state = chatState(tester);
      final scrollable = listScrollable(tester);
      final px0 = scrollable.position.pixels; // 贴底 = 0
      expect(turnWrap(), findsOneWidget);
      final writes0 = writes(state);
      await tester.tap(turnWrap());
      // 预补偿已同步执行(pixels0 + H_est):这就是 F+1 帧上屏的位置
      final prePx = scrollable.position.pixels;
      await tester.pumpAndSettle();
      final hReal = expandCache(state)['t1'];
      expect(hReal, isNotNull, reason: 'postFrame 实测 ΔH 入缓存');
      expect((prePx - px0 - hReal!).abs(), lessThanOrEqualTo(1.0),
          reason: 'fold:展开向首帧残差 ≤1px(估算吃真实样式 + 组内工具行精确高)');
      expect(writes(state) - writes0, lessThanOrEqualTo(2), reason: 'fold:一次 tap 视口写点 ≤2(预跳 + 至多一次校正)');
      // 收起(缓存命中)+ 再展开(缓存 + 指纹命中)→ 0 次 TextPainter 估算
      final est0 = estimates(state);
      await tapGroupHead(tester, turnWrap());
      await tester.pumpAndSettle();
      scrollable.position.jumpTo(0);
      await tester.pumpAndSettle();
      await tester.tap(turnWrap());
      await tester.pumpAndSettle();
      expect(estimates(state), est0, reason: 'fold G8:第二次展开/收起预排零 TextPainter(指纹命中)');
      expect(expandCache(state)['t1'], moreOrLessEquals(hReal, epsilon: 0.5), reason: '缓存不漂移');
    });

    testWidgets('F6a 短会话「展开后仍不足视口」:预跳被跳过,pixels 前后均为 0', (tester) async {
      await pumpApp(tester);
      // 只有一组的短会话:展开后内容仍 < 视口(maxScrollExtent 保持 0)
      ingest(100, 'turn/start', {'turn': 1});
      ingest(101, 'tool/call', toolCall('c1', 'read', '{"path":"a.txt"}'));
      ingest(102, 'tool/result', toolResult('c1', 'read 完成'));
      ingest(103, 'assistant/message', note('短会话叙述一'));
      ingest(104, 'turn/end', {'turn': 1, 'reason': {'kind': 'completed'}});
      await tester.pumpAndSettle();
      final state = chatState(tester);
      final scrollable = listScrollable(tester);
      expect(turnWrap(), findsOneWidget);
      expect(scrollable.position.maxScrollExtent, 0.0, reason: '前置:短会话不可滚(newMaxEst==0 场景)');
      expect(writes(state), 0);
      await tester.tap(turnWrap());
      // 预跳同步段:tap 返回时 pixels 必须仍为 0(跳过预跳,不写视口)
      expect(scrollable.position.pixels, 0.0, reason: 'fold:newMaxEst==0 → 显式跳过预跳(不制造越界帧)');
      await tester.pump();
      expect(scrollable.position.pixels, 0.0, reason: '首帧不越界(无白区)');
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
      expect(scrollable.position.maxScrollExtent, 0.0, reason: '展开后仍不足视口');
      expect(scrollable.position.pixels, 0.0);
      expect(writes(state), 0, reason: 'fold:无预跳也无校正(没有任何可写点)');
    });

    testWidgets('F6b 短会话「展开后可滚」:预跳落在新 max 内,pixels 不越界不回弹', (tester) async {
      // 小视口让「收起刚好装下、展开后越过」的窗口足够宽(避免薄边界脆测)
      tester.view.physicalSize = const Size(500, 600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await pumpApp(tester);
      // A4/A5:块默认收起,组展开只加「块头」——用多个 step 的工具调用撑出
      // 足够多的过程块(每 step 一块),让展开增量越过小视口。
      // 合并语义:相邻过程块会并成一个块头,这里给每 step 补一条带 tool-call
      // 的过程叙述(次级输出)把过程块隔开,保持「每 step 一个块头」的几何前提。
      ingest(100, 'turn/start', {'turn': 1});
      for (var i = 1; i <= 20; i++) {
        ingest(100 + i * 2, 'tool/call', {
          'callId': 'c$i',
          'name': 'read',
          'step': i,
          'arguments': '',
        });
        ingest(101 + i * 2, 'tool/result', {
          ...toolResult('c$i', 'read 完成'),
          'step': i,
        });
        ingest(150 + i, 'assistant/message', {
          'turn': 1,
          'step': i,
          'message': {
            'role': 'assistant',
            'content': [
              {'type': 'text', 'text': '步骤 $i 过程叙述'},
              {'type': 'tool-call', 'callId': 'c$i', 'name': 'read'},
            ],
          },
        });
      }
      ingest(200, 'assistant/message', note('叙述一\n叙述二\n叙述三\n叙述四\n叙述五\n叙述六'));
      ingest(201, 'turn/end', {'turn': 1, 'reason': {'kind': 'completed'}});
      await tester.pumpAndSettle();
      final state = chatState(tester);
      final scrollable = listScrollable(tester);
      expect(turnWrap(), findsOneWidget);
      expect(scrollable.position.maxScrollExtent, 0.0,
          reason: '前置:展开前不可滚(短会话;用例数据需保持此几何)');
      await tester.tap(turnWrap());
      await tester.pump();
      // 首帧:预跳已同步执行,且不得越界(越界 = 下一帧 applyContentDimensions
      // 拉回 → 白区/回弹)
      expect(scrollable.position.pixels, greaterThanOrEqualTo(0.0));
      expect(scrollable.position.pixels, lessThanOrEqualTo(scrollable.position.maxScrollExtent + 0.5),
          reason: 'fold:展开后可滚 —— 首帧 pixels 已在新 max 内(无白区)');
      await tester.pumpAndSettle();
      expect(scrollable.position.maxScrollExtent, greaterThan(0.0),
          reason: '展开后内容越过视口(可滚)');
      final px = scrollable.position.pixels;
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
      expect(scrollable.position.pixels, moreOrLessEquals(px, epsilon: 0.5), reason: '无回弹(位置已稳定)');
      // A2:短会话(maxScrollExtent≈0)展开不做预跳,postFrame 越界回滚到点击前
      // 位置(= 0)也无写点——组头随内容自然上滚(整合裁决 ②)。
      expect(writes(state), 0, reason: 'A2/整合裁决 ②:短会话展开视口保持,不写像素');
    });

    testWidgets('F12 展开态但缓存缺失(closed 组)→ 折叠不误判为展开', (tester) async {
      await pumpApp(tester);
      // 长历史 + 一个已闭合回合(A2 后 open 组不再预补偿,本用例改用 closed
      // 组覆盖「expanded==true 且 cached==null」的收起向判定)。
      for (var i = 0; i < 10; i++) {
        work.debugIngestEventForTest(userEvent(i, '这是一条比较长的用户消息用来撑出滚动距离 $i ' * 2, 'r$i'));
      }
      ingest(100, 'turn/start', {'turn': 1});
      for (var i = 0; i < 4; i++) {
        ingest(101 + i * 2, 'tool/call', toolCall('c$i', 'read', '{"path":"a$i"}'));
        ingest(102 + i * 2, 'tool/result', toolResult('c$i', 'read 完成'));
      }
      ingest(120, 'assistant/message', note('进行中的叙述'));
      ingest(121, 'turn/end', {'turn': 1, 'reason': {'kind': 'completed'}});
      await tester.pumpAndSettle();
      final state = chatState(tester);
      final scrollable = listScrollable(tester);
      await tester.tap(turnWrap());
      await tester.pumpAndSettle();
      expect(expandCache(state)['t1'], isNotNull, reason: '前置:展开已写入缓存');
      expect(find.text('思考与工具'), findsOneWidget, reason: '前置:组已展开(块头可见)');
      (state as dynamic).debugClearExpandCacheForTest();
      await tester.pump();
      expect(expandCache(state), isEmpty, reason: '前置:缓存已清、组仍展开');
      final est0 = estimates(state);
      final px0 = scrollable.position.pixels;
      await tapGroupHead(tester, turnWrap());
      // 旧实现:估算分支把方向硬编码为展开向 → 预跳 pixels+H_est,越界后
      // 被折叠收缩的新 max clamp 到最旧端(会话最上头)。
      expect(scrollable.position.pixels, moreOrLessEquals(px0, epsilon: 1.0),
          reason: 'fold:收起向缓存缺失 → 放弃预补偿,绝不按展开向预跳');
      await tester.pumpAndSettle();
      expect(estimates(state), est0, reason: 'fold:收起向缺失缓存不消耗 TextPainter 估算');
      expect(find.text('思考与工具'), findsNothing, reason: '组已收起(postFrame 校正兜底)');
      expect(scrollable.position.pixels,
          lessThanOrEqualTo(scrollable.position.maxScrollExtent + 0.5),
          reason: 'pixels 不越界(不会跳最旧端)');
    });

    testWidgets('F13 工具行展开态但缓存缺失 → 折叠不误判为展开', (tester) async {
      await pumpApp(tester);
      for (var i = 0; i < 10; i++) {
        work.debugIngestEventForTest(userEvent(i, '这是一条比较长的用户消息用来撑出滚动距离 $i ' * 2, 'r$i'));
      }
      ingest(100, 'turn/start', {'turn': 1});
      ingest(101, 'tool/call', toolCall('c1', 'read', '{"path":"a.txt"}'));
      ingest(102, 'tool/result', toolResult('c1', 'read 完成'));
      ingest(120, 'assistant/message', note('叙述'));
      ingest(121, 'turn/end', {'turn': 1, 'reason': {'kind': 'completed'}});
      await tester.pumpAndSettle();
      final state = chatState(tester);
      final scrollable = listScrollable(tester);
      await tester.tap(turnWrap()); // 展开组,块头透出
      await tester.pumpAndSettle();
      // A4:工具行在「思考与工具」块内,块默认收起——先展开块。
      await tester.tap(find.text('思考与工具'));
      await tester.pumpAndSettle();
      final toolRow = find.byWidgetPredicate((w) => w.runtimeType.toString() == '_ToolRow');
      expect(toolRow, findsOneWidget, reason: '前置:展开组 + 块后工具行可见');
      // 点头部而非中心:展开后工具行变高,中心落在展开区(不在 InkWell 内)
      Future<void> tapToolHead() async {
        final r = tester.getRect(toolRow);
        await tester.tapAt(Offset(r.left + r.width / 2, r.top + 10));
      }

      await tapToolHead(); // 展开工具行(写入缓存)
      await tester.pumpAndSettle();
      expect(find.text('参数'), findsOneWidget, reason: '前置:工具行已展开');
      (state as dynamic).debugClearExpandCacheForTest();
      await tester.pump();
      expect(expandCache(state), isEmpty, reason: '前置:缓存已清、工具行仍展开');
      final est0 = estimates(state);
      final before = tester.getRect(toolRow);
      await tapToolHead();
      await tester.pumpAndSettle();
      expect(estimates(state), est0, reason: 'fold:收起向缺失缓存 → 放弃预补偿(不误判为展开向),不消耗估算');
      expect(find.text('参数'), findsNothing, reason: '工具行已收起');
      // 锚定语义不变:折叠后工具行自身顶缘钉回原位(postFrame 实测校正兜底)
      expect((tester.getRect(toolRow).top - before.top).abs(), lessThanOrEqualTo(1.0),
          reason: 'fold:工具行收起后顶缘 ±1px');
      expect(scrollable.position.pixels,
          lessThanOrEqualTo(scrollable.position.maxScrollExtent + 0.5),
          reason: 'pixels 不越界(不会跳最旧端)');
    });

    testWidgets('F7 字号档变化 → 展开缓存全清(跨环境不串值)', (tester) async {
      final store = await pumpApp(tester);
      injectScrollableContent();
      await tester.pumpAndSettle();
      final state = chatState(tester);
      await tester.tap(turnWrap());
      await tester.pumpAndSettle();
      expect(expandCache(state)['t1'], isNotNull, reason: '前置:已写入展开缓存');
      await store.setWorkFontSizeScale(1.15);
      // 下一次重建(新事件)触发 _invalidateHeightsIfNeeded 的 envChanged 分支
      work.debugIngestEventForTest(userEvent(900, '触发重建的新消息', 'r900'));
      await tester.pumpAndSettle();
      expect(expandCache(state), isEmpty, reason: 'fold:字号档变化必须清 _expandHeightCache/_expandHeightSig');
    });

    testWidgets('F8 切会话 → 展开缓存全清(同键跨会话不串值)', (tester) async {
      await pumpApp(tester);
      injectScrollableContent();
      await tester.pumpAndSettle();
      final state = chatState(tester);
      await tester.tap(turnWrap());
      await tester.pumpAndSettle();
      expect(expandCache(state), isNotEmpty, reason: '前置:已写入展开缓存');
      work.sendSinkForTest = (_) {};
      work.subscribe('OTHER'); // subscribedId 变化 → envChanged 分支
      await tester.pumpAndSettle();
      expect(expandCache(state), isEmpty, reason: 'fold:\'t1\' 这类键跨会话重号,切会话必须清展开缓存');
      work.sendSinkForTest = null;
    });

    testWidgets('F9 组内工具行展开:锚行 dy ≤1px(嵌套折叠同样吃精确估算)', (tester) async {
      await pumpApp(tester);
      injectScrollableContent();
      await tester.pumpAndSettle();
      final state = chatState(tester);
      final writes0 = writes(state);
      // 先展开组,再展开「思考与工具」块,工具行才透出(A4/A5 默认收起)
      await tester.tap(turnWrap());
      await tester.pumpAndSettle();
      await tester.tap(find.text('思考与工具'));
      await tester.pumpAndSettle();
      final toolRow = find.byWidgetPredicate((w) => w.runtimeType.toString() == '_ToolRow');
      expect(toolRow, findsOneWidget);
      final before = tester.getRect(toolRow);
      final writesMid = writes(state);
      await tester.tap(toolRow);
      await tester.pumpAndSettle();
      final after = tester.getRect(toolRow);
      expect((after.top - before.top).abs(), lessThanOrEqualTo(1.0),
          reason: 'fold:工具行展开后自身顶缘钉回原位(R4 锚定语义,嵌套行同样走精确估算)');
      expect(writes(state) - writesMid, lessThanOrEqualTo(2), reason: 'fold:一次 tap 写点 ≤2');
      expect(writesMid, greaterThanOrEqualTo(writes0));
    });

    testWidgets('F10 组内 tool 行状态变化(closed 组)→ 指纹失效、重新估算', (tester) async {
      await pumpApp(tester);
      // A2 后 open 组不预补偿,本用例改用 closed 组:turn/end 时工具仍「运行中」,
      // 晚到的 result 在下一回合开启后回填该行状态 → 指纹必须失效。
      ingest(100, 'turn/start', {'turn': 1});
      ingest(101, 'tool/call', toolCall('c1', 'read', '{"path":"a.txt"}'));
      ingest(103, 'assistant/message', note('状态变化用例叙述'));
      ingest(104, 'turn/end', {'turn': 1, 'reason': {'kind': 'completed'}});
      await tester.pumpAndSettle();
      final state = chatState(tester);
      expect(turnWrap(), findsOneWidget);
      // 展开(指纹含 toolName=read + 状态 'r')→ 缓存写入实测 H
      await tester.tap(turnWrap());
      await tester.pumpAndSettle();
      final h0 = expandCache(state)['t1'];
      expect(h0, isNotNull, reason: '前置:运行中状态已写入展开缓存');
      final est0 = estimates(state);
      // 新回合开启后,晚到的结果回填第 1 回合工具行:运行中 → 完成(指纹失效)
      ingest(200, 'turn/start', {'turn': 2});
      ingest(201, 'tool/result', toolResult('c1', 'read 完成'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(expandCache(state)['t1'], h0, reason: 'owner 换代不清缓存(只让指纹失效)');
      // 第 1 回合组(两个 turnGroup,按 group.key 精确定位)
      final g1 = find.byWidgetPredicate(
        (w) => w.runtimeType.toString() == '_TurnGroupRow' && (w as dynamic).group.key == 't1',
      );
      expect(g1, findsOneWidget);
      // 收起:指纹不符 → 放弃预补偿(不拿过期 H 预跳),不触发估算
      await tapGroupHead(tester, g1);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(estimates(state), est0, reason: '收起向指纹不符 = 放弃预补偿,不消耗估算');
      // 再展开:指纹不符 → 重新估算(旧实现只比 key,会误用运行中的旧 H)
      await tester.tap(g1);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(estimates(state), est0 + 1,
          reason: 'review:toolName/状态(运行中→完成)必须进指纹 → 缓存不命中、重新估算');
    });

    testWidgets('F11 FileEditsCard 6 文件二级展开:零位移锚点不抖(残差 0、dy ±1)', (tester) async {
      await pumpApp(tester);
      // 先铺长历史(可滚,max 足够大)→ 卡片展开时 pixels0 不贴最旧端
      for (var i = 0; i < 10; i++) {
        work.debugIngestEventForTest(userEvent(i, '这是一条比较长的用户消息用来撑出滚动距离 $i ' * 2, 'r$i'));
      }
      ingest(100, 'turn/start', {'turn': 1});
      for (var i = 0; i < 6; i++) {
        // edit + 路径 → _deriveFileEdits 每条一个 WorkFileEdit(>4 才有二级按钮)
        ingest(101 + i * 2, 'tool/call', {
          'callId': 'f$i',
          'name': 'edit',
          'arguments': {'path': 'lib/f$i.dart'},
        });
        ingest(102 + i * 2, 'tool/result', toolResult('f$i', 'ok'));
      }
      ingest(200, 'assistant/message', note('文件卡用例叙述'));
      ingest(201, 'turn/end', {'turn': 1, 'reason': {'kind': 'completed'}});
      await tester.pumpAndSettle();
      final state = chatState(tester);
      final scrollable = listScrollable(tester);
      await tester.tap(turnWrap()); // 展开组,让 FileEditsCard 透出
      await tester.pumpAndSettle();
      // 组盒展开后比视口高:回到视觉底,让卡片(组尾)进入视口可点区
      scrollable.position.jumpTo(0);
      await tester.pumpAndSettle();
      final btn = find.text('全部 6 个文件');
      expect(btn, findsOneWidget, reason: '前置:6 文件(>4)出现二级展开按钮');
      final listRect = tester.getRect(find.byType(ListView));
      final btnRect = tester.getRect(btn);
      expect(btnRect.top, greaterThanOrEqualTo(listRect.top), reason: '前置:按钮在视口内(可点)');
      expect(btnRect.bottom, lessThanOrEqualTo(listRect.bottom), reason: '前置:按钮在视口内(可点)');
      final before = btnRect.top;
      final px0 = scrollable.position.pixels;
      final writes0 = writes(state);
      final est0 = estimates(state);
      await tester.tap(btn);
      // 卡片底缘挂在固定 offset 上(_allOpen 只在按钮之前插行)→ 按钮屏幕位置
      // 不变:预补偿应显式跳过(prePx == px0),否则先推 42px 再被 postFrame
      // 拉回 = 一帧抖动。
      expect(scrollable.position.pixels, px0, reason: 'fold:二级展开对按钮锚点零位移 → 不预跳(不写视口)');
      await tester.pumpAndSettle();
      expect(estimates(state), est0, reason: 'fold:零位移锚点不需要 TextPainter 估算');
      // 按钮标签原地变「收起」(同一锚点):rect 前后对比 = 真实锚定判据
      expect(find.text('收起'), findsOneWidget);
      expect((tester.getRect(find.text('收起')).top - before).abs(), lessThanOrEqualTo(1.0),
          reason: 'fold:锚行(二级按钮)顶缘不动 ±1px(残留 0,无抖动)');
      expect(writes(state) - writes0, 0, reason: 'fold:零位移锚点全程不写视口');
    });
  });
}
