// 视口交互组(甲组)单测 —— R1-R4 的可测纯函数 + R5 归档确认弹窗 + R2/R4 widget 行为
// + B5-1 思维链链路(G1 chunk 分道 / G3 start 语义拆开 / G4 start 清空帧守卫,
// 见文件末尾三组;store 侧行为走 feedFrameForTest 正常分发路径)。
// 配套 work_screen.dart 内的 public 纯函数区(workShouldExitBottomMode /
// workShouldRestoreBottomMode / layoutRailTicks / railTickIndexAtY /
// workRailTurnGroups / estimateJumpPixels / workRailSummaryFor)。
// 纯逻辑用例不依赖 golden;widget 用例不起真实 socket(WorkStore.sendSinkForTest
// 驱动,同 work_fold_test 配置),LensStore 用 SharedPreferences mock(beta 开关
// 默认关 → WorkScreen.initState 的 attach 走 detach 快路径,不建 socket)。
import 'package:flutter/material.dart';
// ScrollDirection 只由 rendering.dart 导出(work_screen.dart 同款处理)
import 'package:flutter/rendering.dart';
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

  // SDK 构造签名(3.47 实证):ScrollUpdate/ScrollEnd/UserScroll 的 context 均
  // required;FixedScrollMetrics 需要 devicePixelRatio。
  ScrollUpdateNotification upd(FixedScrollMetrics m, BuildContext ctx, {dynamic drag}) =>
      ScrollUpdateNotification(metrics: m, context: ctx, dragDetails: drag);
  UserScrollNotification usr(FixedScrollMetrics m, BuildContext ctx, ScrollDirection dir) =>
      UserScrollNotification(metrics: m, context: ctx, direction: dir);
  ScrollEndNotification end(FixedScrollMetrics m, BuildContext ctx) =>
      ScrollEndNotification(metrics: m, context: ctx);

  FixedScrollMetrics metrics({double pixels = 0, double max = 500}) => FixedScrollMetrics(
        minScrollExtent: 0,
        maxScrollExtent: max,
        pixels: pixels,
        viewportDimension: 600,
        axisDirection: AxisDirection.up, // reverse 列表语义
        devicePixelRatio: 3.0,
      );

  /// [initialPrefs] 预置 SharedPreferences(如 {'lens.workRailSide':'right'});
  /// 默认空表 = 定位条默认左侧。
  Future<(LensStore, BuildContext)> pumpApp(WidgetTester tester, {Map<String, Object>? initialPrefs}) async {
    SharedPreferences.setMockInitialValues(initialPrefs ?? {});
    final store = LensStore(await SharedPreferences.getInstance());
    BuildContext? ctx;
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (c) {
          ctx = c;
          // 测试环境声明"减少动态效果":_Cursor 光标闪烁是无限 repeat 动画,
          // 会让 pumpAndSettle 永不收敛;实现端按无障碍语义响应此标志
          // (常显不闪),断言语义(视口写点/补偿/回收基线)不受影响。
          // 在 MaterialApp 内基于真实 data copyWith,_StreamingRow 读到的
          // size/textScaler 等保持不变。
          return MediaQuery(
            data: MediaQuery.of(c).copyWith(disableAnimations: true),
            child: WorkScreen(store: store),
          );
        },
      ),
    ));
    return (store, ctx!);
  }

  /// 注入可滚内容:10 条长 user 消息(撑出 maxScrollExtent) + 一个已闭合 turn 组
  /// (tool 明细折叠在 _TurnGroupRow 后面,答案气泡提升到组外)。
  void injectScrollableContent() {
    for (var i = 0; i < 10; i++) {
      work.debugIngestEventForTest(userEvent(i, '这是一条比较长的用户消息用来撑出滚动距离 $i ' * 2, 'r$i'));
    }
    ingest(100, 'turn/start', {'turn': 1});
    ingest(101, 'tool/call', {'callId': 'c1', 'name': 'grep', 'arguments': '{"pattern":"x"}'});
    // call 必须配 result:无结果(toolOk=null)的工具行渲染 running spinner
    // (_ToolRow:2566,CircularProgressIndicator 无限动画),pumpAndSettle 永不收敛
    ingest(102, 'tool/result', {
      'callId': 'c1',
      'message': {'content': [
        {'type': 'text', 'text': 'grep 完成'}
      ]}
    });
    ingest(103, 'assistant/message', {
      'message': {'content': [
        {'type': 'text', 'text': '中间叙述一行'}
      ]}
    });
    ingest(104, 'turn/end', {'turn': 1, 'reason': {'kind': 'completed'}});
  }

  /// 定位条命中带取样 x(距贴边侧 42):左侧 inset 32 + 宽 36 → [32,68],
  /// 右侧 inset 20 + 宽 44 → [20,64],42 在两档侧别下都落在带内。
  double railHitX(Rect listRect, {bool onLeft = true}) => onLeft ? listRect.left + 42 : listRect.right - 42;

  group('R2/D2 底部模式退出判定(workShouldExitBottomMode)', () {
    testWidgets('① dragDetails!=null 即退出;无 dragDetails 的通知不退出', (tester) async {
      final (_, ctx) = await pumpApp(tester);
      // 用户拖动(dragDetails != null)→ 退出
      expect(
          workShouldExitBottomMode(upd(metrics(), ctx, drag: DragUpdateDetails(globalPosition: Offset.zero))),
          isTrue,
          reason: 'D2:用户拖动判定,无位移阈值');
      // R3 拖动 jumpTo / 键盘 clamp 形态:无 dragDetails 的 ScrollUpdate → 不退出
      expect(workShouldExitBottomMode(upd(metrics(), ctx)), isFalse,
          reason: 'C14/B1:程序性 setPixels(无 dragDetails)不得污染模式判定');
      // 键盘 clamp 是 ScrollEnd(metrics 修正)
      expect(workShouldExitBottomMode(end(metrics(), ctx)), isFalse);
    });

    testWidgets('② UserScrollNotification:direction 非 idle 才退出', (tester) async {
      final (_, ctx) = await pumpApp(tester);
      expect(workShouldExitBottomMode(usr(metrics(), ctx, ScrollDirection.reverse)), isTrue, reason: '用户甩动向旧端 → 退出');
      expect(workShouldExitBottomMode(usr(metrics(), ctx, ScrollDirection.forward)), isTrue, reason: '非 idle 的用户滚动都算交互(D2 字面)');
      expect(workShouldExitBottomMode(usr(metrics(), ctx, ScrollDirection.idle)), isFalse, reason: 'idle(停止)通知不得退出');
    });
  });

  group('F1/B1 底部模式恢复判定(workShouldRestoreBottomMode)', () {
    // pixels 是独立入参(widget 层传 _scroll.position.pixels,内含 hasClients
    // 守卫),notification 的 metrics.pixels 不参与判定——两参分开传。
    testWidgets('⑫ (a)拖动中贴底恢复;(b)ScrollEnd 停底恢复;离底/程序性 update/方向通知不恢复', (tester) async {
      final (_, ctx) = await pumpApp(tester);
      // (a) 拖动中贴底:ScrollUpdate + dragDetails + pixels<=epsilon
      expect(
          workShouldRestoreBottomMode(
              upd(metrics(pixels: 0), ctx, drag: DragUpdateDetails(globalPosition: Offset.zero)), 0),
          isTrue,
          reason: 'F1(a):手指未松拖到视觉底即恢复底部模式');
      // (b) 滚动结束停在底:惯性收敛后 ScrollEnd + pixels<=epsilon
      expect(workShouldRestoreBottomMode(end(metrics(pixels: 0), ctx), 0), isTrue,
          reason: 'F1(b):惯性/程序滚动停在视觉底 → 恢复(含 R1 交接帧/键盘 clamp 拉进 epsilon 的正确语义)');
      // 不恢复:pixels 离底(> epsilon)——两分支都以贴底为前提
      expect(
          workShouldRestoreBottomMode(
              upd(metrics(pixels: 300), ctx, drag: DragUpdateDetails(globalPosition: Offset.zero)), 300),
          isFalse,
          reason: 'pixels>epsilon 不得恢复');
      expect(workShouldRestoreBottomMode(end(metrics(pixels: 300), ctx), 300), isFalse);
      // 不恢复:贴底但无 dragDetails 的 ScrollUpdate(ballistic 中间帧)——
      // 惯性飞掠贴底一瞬不得提前恢复,由 ScrollEnd 定格后兜底
      expect(workShouldRestoreBottomMode(upd(metrics(pixels: 1.5), ctx), 1.5), isFalse,
          reason: 'ballistic 帧(无 dragDetails)不满足 (a);(b) 只认 ScrollEnd');
      // 不恢复:UserScrollNotification(idle 方向通知)——防止恢复边与退出边
      // 在方向通知上抖动(SDK idle 收尾先于/伴随 ScrollEnd 到达)
      expect(workShouldRestoreBottomMode(usr(metrics(pixels: 0), ctx, ScrollDirection.idle), 0), isFalse,
          reason: '方向通知非恢复事件');
    });
  });

  group('R3 均匀刻度布局(layoutRailTicks)', () {
    test('③ 均匀分布:每回合等高,总高恰为可用高', () {
      final ticks = layoutRailTicks([300, 150, 50], 600);
      expect(ticks, [200.0, 200.0, 200.0], reason: '均匀分布不按内容高度加权');
    });

    test('⑤ 物理极限:每颗低于 4px 时从最旧端截断,保最新端可达', () {
      // 100 回合 × 600px → 每颗 6px ≥ 4,不截断
      final ticks = layoutRailTicks(List<double>.filled(100, 10), 600);
      expect(ticks.length, 100, reason: '每颗 6px ≥ 4px 下限,不截断');
      for (final t in ticks) {
        expect(t, 6.0);
      }
      // 200 回合 → 每颗 3px < 4px → 截断到 floor(600/4)=150 颗,每颗 4px
      final ticks2 = layoutRailTicks(List<double>.filled(200, 10), 600);
      expect(ticks2.length, 150, reason: '每颗 4px 物理极限,保最新端可达');
      for (final t in ticks2) {
        expect(t, 4.0);
      }
    });
  });

  group('F3/B2a 刻度回合归组(workRailTurnGroups)', () {
    WorkItem it(String key, String kind, {String text = ''}) => WorkItem(key: key, kind: kind, text: text);
    double h(String key) => 100; // 均一高度,断言按行数求和

    test('⑬ 一来一回成一颗(含 turnwrap/answer/loose 归属);连发用户消息合并;两个回合两颗', () {
      // user + wrapper + answer 裸行 + loose tool = 1 颗,锚 user 行
      // (F7:返回三元组 (高度, key, 锚行 seq);helper 不带 seq → 分量 -1)
      final one = workRailTurnGroups([it('u1', 'user'), it('w1', 'turnGroup'), it('a1', 'assistant'), it('tl1', 'tool')], '', h);
      expect(one, [(400.0, 'u1', -1)], reason: '回合内所有行(turnwrap/answer 裸行/loose 工具行)归起点回合');
      // 连发多条用户消息合并为同一回合(回合尚无回复内容 → 新起点并入)
      final burst = workRailTurnGroups([it('u1', 'user'), it('u2', 'user'), it('u3', 'user')], '', h);
      expect(burst, [(300.0, 'u1', -1)], reason: '连发合并,不再每行一颗(修刻度过多)');
      // 两个完整回合 = 2 颗
      final two = workRailTurnGroups([
        it('u1', 'user'),
        it('w1', 'turnGroup'),
        it('a1', 'assistant'),
        it('u2', 'user'),
        it('w2', 'turnGroup'),
      ], '', h);
      expect(two, [(300.0, 'u1', -1), (200.0, 'u2', -1)], reason: '有内容的回合遇新起点才开新回合');
    });

    test('⑭ 无回复纯用户自成一颗;loose 平铺段归属其前 user 起点;头部无起点遗留段自成首颗', () {
      // 无回复纯用户:只含 user 行的一颗
      expect(workRailTurnGroups([it('u1', 'user')], '', h), [(100.0, 'u1', -1)]);
      // turn/start 出窗的 loose 平铺段 → 天然归其前面的 user 起点(方案 A 鲁棒性)
      final loose = workRailTurnGroups([it('u1', 'user'), it('tool-a', 'tool'), it('tool-b', 'tool'), it('a1', 'assistant')], '', h);
      expect(loose, [(400.0, 'u1', -1)]);
      // 分页窗口最旧端(起点行已出窗)→ 遗留段自成首颗,锚取段首行(锚行必在
      // items 内,跳转寻址天然命中)
      final headless = workRailTurnGroups([it('w0', 'turnGroup'), it('tool-0', 'tool'), it('u1', 'user')], '', h);
      expect(headless, [(200.0, 'w0', -1), (100.0, 'u1', -1)]);
    });

    test('⑮ command 行算回合起点;流式行高度归最后一回合;空会话纯流式单独成颗', () {
      // /命令是用户动作回合起点;回合有内容后,紧随的 user 行开新回合
      final cmd = workRailTurnGroups([it('cmd-1', 'command'), it('w1', 'turnGroup'), it('u2', 'user')], '', h);
      expect(cmd, [(200.0, 'cmd-1', -1), (100.0, 'u2', -1)], reason: 'command 是起点(任务书拍板)');
      // 流式行(__streaming__)高度并入最后一个回合,不新增刻度
      final streaming = workRailTurnGroups([it('u1', 'user'), it('a1', 'assistant')], '流式输出中…', h);
      expect(streaming, [(300.0, 'u1', -1)], reason: '流式行高度归最后一个回合');
      // items 为空的纯流式首帧:单独成颗,锚保留 '__streaming__'
      // (跳转/气泡特判路径与旧行为一致;F7:seq 分量 -1)
      expect(workRailTurnGroups(const [], '流式输出中…', h), [(100.0, '__streaming__', -1)]);
      // 空会话无流式:零颗
      expect(workRailTurnGroups(const [], '', h), isEmpty);
    });
  });

  group('R3/D5 跳转映射(estimateJumpPixels + railTickIndexAtY)', () {
    test('⑥ 顶对齐 16px:目标行 offset 上端落在视口顶缘下方 16px;最新端收敛到 0', () {
      // builder 序(0=最新端):三行各 100,视口 300
      final mid = estimateJumpPixels(
        builderHeights: [100, 100, 100],
        targetBuilderIndex: 2, // 最旧行
        viewportExtent: 300,
        maxScrollExtent: 400,
      );
      // 行上端 offset = 8(底 pad)+300+8(顶 pad,F6(b) 双侧计入) → pixels = 316-300+16 = 32
      expect(mid, 32.0, reason: 'F6(b):ListView vertical:8 双侧 padding 计入(原单侧算偏小 8)');
      final newest = estimateJumpPixels(
        builderHeights: [100, 100, 100],
        targetBuilderIndex: 0,
        viewportExtent: 300,
        maxScrollExtent: 400,
      );
      expect(newest, 0.0, reason: '目标最新端(流式行)→ 贴底');
    });

    test('⑦ 拖动 y → 刻度 index:0=最旧端,累计区间命中', () {
      final ticks = [30.0, 60.0, 30.0];
      expect(railTickIndexAtY(ticks, 10), 0);
      expect(railTickIndexAtY(ticks, 40), 1);
      expect(railTickIndexAtY(ticks, 100), 2, reason: '累计区间 [90,120) 属 tick2');
      expect(railTickIndexAtY(ticks, 118), 2);
      expect(railTickIndexAtY(ticks, 1000), 2, reason: '超出下界收敛到最后一颗');
      expect(railTickIndexAtY(const [], 0), -1);
    });
  });

  group('R3/D4 摘要(workRailSummaryFor / workRailStreamingSummary)', () {
    test('⑧ turnGroup=组内首条消息摘要;tool 行=工具调用前缀;长文本截 80 字', () {
      final g = WorkTurnGroup(key: 't1', startSeq: 1)
        ..notes.add(WorkItem(key: 'k1', kind: 'assistant', text: '第一段叙述'))
        ..toolRows.add(WorkItem(key: 'k2', kind: 'tool', toolName: 'read'));
      expect(workRailSummaryFor(WorkItem(key: 'w', kind: 'turnGroup', group: g)), '第一段叙述');
      expect(workRailSummaryFor(WorkItem(key: 'k2', kind: 'tool', toolName: 'grep')), '工具调用：grep');
      final long = '长' * 120;
      final clamped = workRailSummaryFor(WorkItem(key: 'k3', kind: 'user', text: long));
      expect(clamped.length, 81, reason: '80 字 + 省略号');
      expect(clamped.endsWith('…'), isTrue);
      expect(workRailStreamingSummary('流式首行\n第二行'), '流式首行');
    });
  });

  group('R5 归档确认弹窗(D6)', () {
    testWidgets('⑨ 取消不归档;确认才发 session_archive(先弹窗后置 busy)', (tester) async {
      final frames = <Map<String, dynamic>>[];
      await pumpApp(tester);
      work.sendSinkForTest = frames.add;
      work.sessions.value = [WorkSessionRow(sessionId: 'S1', title: '测试会话', updatedAt: 1700000000000)];
      // B1 契约(store.isSessionListGroupExpanded):无 running 成员的组默认折叠,
      // 而归档按钮在展开后的成员 tile 上——override 展开未分组组再断言。
      work.setGroupExpanded(WorkStore.ungroupedGroupKey, true);
      await tester.pumpAndSettle();

      final archiveBtn = find.byTooltip('归档会话');
      expect(archiveBtn, findsOneWidget);

      // 第一次:弹窗 → 取消 → 不发帧
      await tester.tap(archiveBtn);
      await tester.pumpAndSettle();
      expect(find.text('归档会话?'), findsOneWidget, reason: 'D6:title=归档会话?');
      expect(find.textContaining('会话不会丢失，可在历史页查看归档记录'), findsOneWidget, reason: '文案对齐批量归档先例');
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(frames.whereType<Map<String, dynamic>>().where((f) => f['type'] == 'session_archive'), isEmpty,
          reason: '取消不归档');

      // 第二次:弹窗 → 确认 → 发帧(先弹窗后置 busy 的顺序由 D6 固定)
      await tester.tap(archiveBtn);
      await tester.pumpAndSettle();
      expect(find.text('归档会话?'), findsOneWidget);
      await tester.tap(find.text('归档'));
      await tester.pumpAndSettle();
      final archives = frames.whereType<Map<String, dynamic>>().where((f) => f['type'] == 'session_archive').toList();
      expect(archives, hasLength(1), reason: '确认后才走现有 archiveSession 流程');
      expect(archives.single['sessionId'], 'S1');
    });
  });

  group('R2/R4 widget 行为', () {
    testWidgets('⑩ R2:用户拖动退出底部模式→回底按钮出现→点按钮回底', (tester) async {
      await pumpApp(tester);
      work.subscribe('S');
      await tester.pump();
      injectScrollableContent();
      await tester.pumpAndSettle();

      // 进入会话默认底部模式(无回底按钮)
      expect(find.byIcon(Icons.arrow_downward), findsNothing);

      // 用户向下滑(看旧内容:reverse 列表旧内容在视觉上方)→ dragDetails != null
      // → 退出底部模式 → 按钮出现
      await tester.drag(find.byType(ListView), const Offset(0, 160));
      await tester.pumpAndSettle();
      expect(find.byIcon(Icons.arrow_downward), findsOneWidget, reason: 'D2 无位移阈值,拖动即退出');

      final scrollable = tester.state<ScrollableState>(find.byType(Scrollable).first);
      expect(scrollable.position.pixels, greaterThan(kWorkBottomEpsilon));

      // 点回底按钮 → animateTo(0) + 置回底部模式 → 按钮消失、贴底
      await tester.tap(find.byIcon(Icons.arrow_downward));
      await tester.pumpAndSettle();
      expect(find.byIcon(Icons.arrow_downward), findsNothing, reason: '回底后模式复位,按钮撤下');
      expect(scrollable.position.pixels, lessThanOrEqualTo(kWorkBottomEpsilon), reason: 'C3:animateTo(0) 贴底');
    });

    testWidgets('⑪ R4:展开 turnGroup 折叠条,头部视觉位置保持(锚定补偿)', (tester) async {
      await pumpApp(tester);
      work.subscribe('S');
      await tester.pump();
      injectScrollableContent();
      await tester.pumpAndSettle();

      final wrap = find.byWidgetPredicate((w) => w.runtimeType.toString() == '_TurnGroupRow');
      expect(wrap, findsOneWidget, reason: 'turn/end 后产出 turnwrap 行');
      // 未展开时整行 = 折叠条头
      final before = tester.getRect(wrap);

      await tester.tap(wrap); // 头部 tap → 锚定补偿(setTurnExpanded + postFrame 校正)
      await tester.pumpAndSettle();

      final after = tester.getRect(wrap);
      expect((after.top - before.top).abs(), lessThan(2.5),
          reason: 'R4 视口内分支:展开后头部保持点击前像素位(reverse 轴 P+=Δ)');
      // 展开明细可见(toolRows 透出)
      expect(find.text('grep'), findsWidgets);
    });

    testWidgets('⑰ F2/B2c:定位条纯手势显隐——默认隐藏、轻点穿透不激活、拖动认领浮出、松手延迟隐藏', (tester) async {
      await pumpApp(tester);
      work.subscribe('S');
      await tester.pump();
      injectScrollableContent();
      await tester.pumpAndSettle();

      bool railPainted() => tester
          .widgetList<CustomPaint>(
            find.byWidgetPredicate((w) => w is CustomPaint && w.painter.runtimeType.toString() == '_RailPainter'),
          )
          .isNotEmpty;
      expect(railPainted(), isFalse, reason: 'B2c:可滚会话条默认不可见(纯手势驱动),命中层常驻');

      final listRect = tester.getRect(find.byType(ListView));
      // 定位条默认贴左(设置页可切右):命中带 = 左缘内缩 32 + 36 宽 → [32,68],
      // 取样点距左缘 42 恒在带内。
      final hitPoint = Offset(railHitX(listRect), listRect.center.dy);

      // 轻点贴边侧命中区(无位移,不过 slop):tap 穿透给底下控件,条不得浮出,
      // 也不得触发跳转(修复"点贴边侧展开按钮被隐形条截走")
      final tap = await tester.startGesture(hitPoint);
      await tester.pump();
      await tap.up();
      await tester.pump();
      expect(railPainted(), isFalse, reason: '轻点不激活定位条(tap 穿透)');

      // 在贴边侧拖动(位移超 slop):命中层认领 → 条浮出(开始滑动才出现)
      final drag = await tester.startGesture(hitPoint);
      await tester.pump();
      await drag.moveBy(const Offset(0, 30));
      await tester.pump();
      expect(railPainted(), isTrue, reason: '滑动超过 slop 被命中层认领,条立即浮出');

      // 松手 → 跳转 + 独立隐藏 Timer(440ms)到期隐藏
      await drag.up();
      await tester.pumpAndSettle();
      expect(railPainted(), isFalse, reason: 'F2:松手后经 440ms 隐藏 Timer 撤下(覆盖两跳 animateTo 指示期 420ms)');
    });

    testWidgets('⑰-b 右侧偏好:命中带改到右缘(左缘不再有隐形条,旧右缘几何复用)', (tester) async {
      // initialPrefs 驱动 LensStore.workRailSide=right → build 里
      // workRailOnLeft=false → Positioned 右缘 20 + 宽 44(旧几何)。
      await pumpApp(tester, initialPrefs: {'lens.workRailSide': LensStore.workRailSideRight});
      work.subscribe('S');
      await tester.pump();
      injectScrollableContent();
      await tester.pumpAndSettle();

      bool railPainted() => tester
          .widgetList<CustomPaint>(
            find.byWidgetPredicate((w) => w is CustomPaint && w.painter.runtimeType.toString() == '_RailPainter'),
          )
          .isNotEmpty;

      final listRect = tester.getRect(find.byType(ListView));
      Future<bool> dragPaints(double x) async {
        final g = await tester.startGesture(Offset(x, listRect.top + 8 + 120));
        await tester.pump();
        await g.moveBy(const Offset(0, 30));
        await tester.pump();
        final painted = railPainted(); // 认领瞬间取样(松手后 440ms 隐藏)
        await g.up();
        await tester.pumpAndSettle();
        return painted;
      }

      expect(await dragPaints(railHitX(listRect)), isFalse, reason: '右侧偏好:左缘无命中层');
      expect(await dragPaints(railHitX(listRect, onLeft: false)), isTrue,
          reason: '右侧偏好 = 旧实现几何(right:20,44 宽),railHitX 按侧别取坐标');
    });
  });

  group('B4-2 F1/A1 状态窗口判定链(流式补偿视口写点语义)', () {
    Future<ScrollableState> pumpScrollable(WidgetTester tester) async {
      await pumpApp(tester);
      work.subscribe('S');
      await tester.pump();
      injectScrollableContent();
      await tester.pumpAndSettle();
      return tester.state<ScrollableState>(find.byType(Scrollable).first);
    }

    testWidgets('⑱ 非底部模式(用户翻看意图)+流式首现 flush → pixels 不变(一律不写视口)', (tester) async {
      final scrollable = await pumpScrollable(tester);
      // 用户拖动退出底部模式(D2:dragDetails 判定,既有 ⑩ 同款)
      await tester.drag(find.byType(ListView), const Offset(0, 160));
      await tester.pumpAndSettle();
      expect(scrollable.position.pixels, greaterThan(kWorkBottomEpsilon));
      // stream:拖出底部 = 退出跟随(几何冻结开关)
      final chat = tester.state<State>(find.byWidgetPredicate((w) => w.runtimeType.toString() == '_ChatView'));
      expect((chat as dynamic).debugFollowingForTest(), isFalse, reason: 'stream:拖动退出底部模式即冻结跟随');
      final px = scrollable.position.pixels;
      // 流式首现(streamingText '' → 长文本,dH=+整行高):旧几何窗口实现会在
      // 翻看区间 jumpTo(px+H) 拉扯;F1(2) 拍板后非底部模式一律不写视口。
      work.streamingText.value = '流式输出正文第一行内容\n' * 12;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60)); // postFrame 补偿回调执行
      await tester.pumpAndSettle();
      expect(scrollable.position.pixels, px, reason: 'F1(2):非底部模式一律不写视口(核心语义)');
      // stream:冻结快照为空 → 流式行不存在,live 新文本不上屏
      expect(find.textContaining('流式输出正文第一行内容'), findsNothing,
          reason: 'stream:冻结态只渲染快照,不订阅 live(新内容不把视口顶走)');
    });

    testWidgets('⑲ 浮游态(底部模式+pixels>epsilon)保留补偿;贴底免代码保持跟随', (tester) async {
      final scrollable = await pumpScrollable(tester);
      // 浮游态构造:程序性 jumpTo 无 dragDetails 不触发退出判定,_bottomMode 保持 true
      scrollable.position.jumpTo(160);
      await tester.pump();
      // 流式首现 dH=+H → 浮游态(判定链 4 几何窗口内)补偿拉向旧端
      work.streamingText.value = '浮游态补偿验证正文行\n' * 12;
      await tester.pump();
      await tester.pumpAndSettle();
      expect(scrollable.position.pixels, greaterThan(160 + kWorkBottomEpsilon),
          reason: 'F1(4):浮游态保留补偿(escalation jitter-1 拍板)');
      // 贴底:程序性回底(ScrollEnd 停底 → 恢复分支,_bottomMode=true 幂等)
      scrollable.position.jumpTo(0);
      await tester.pumpAndSettle();
      expect(scrollable.position.pixels, lessThanOrEqualTo(kWorkBottomEpsilon));
      // 流式继续增高 → 判定链 3 贴底免代码,reverse 天然跟随,pixels 保持 0
      work.streamingText.value = '${work.streamingText.value}贴底跟随追加行\n';
      await tester.pump();
      await tester.pumpAndSettle();
      expect(scrollable.position.pixels, lessThanOrEqualTo(kWorkBottomEpsilon),
          reason: 'F1(3):贴底免代码,不写视口');
    });
  });

  group('B4-2 F2/A2 流式行回收基线', () {
    Future<ScrollableState> pumpScrollable(WidgetTester tester) async {
      await pumpApp(tester);
      work.subscribe('S');
      await tester.pump();
      injectScrollableContent();
      // 追加内容撑大 maxScrollExtent,保证"拉远超流式行高+cacheExtent"可构造
      for (var i = 100; i < 128; i++) {
        work.debugIngestEventForTest(userEvent(i, '回收测试用撑高消息第 $i 行 ' * 2, 'r$i'));
      }
      await tester.pumpAndSettle();
      return tester.state<ScrollableState>(find.byType(Scrollable).first);
    }

    testWidgets('㉑ 回收→再入序列无整行高单帧跳变(基线不写 null)', (tester) async {
      final scrollable = await pumpScrollable(tester);
      // 建立基线:贴底时流式首现(免代码不写视口,但基线写入 H)
      work.streamingText.value = '流式回收再入验证正文行\n' * 16;
      await tester.pumpAndSettle();
      // 拉远至最旧端(程序性 jumpTo;pixels 远超流式行高+250 → 流式行滚出
      // cacheExtent 被回收,GlobalKey 失效)
      final max = scrollable.position.maxScrollExtent;
      scrollable.position.jumpTo(max);
      await tester.pumpAndSettle();
      final pxRecycled = scrollable.position.pixels; // clamp/布局微调后的稳定基准
      // 回收中下一次 flush:after==null 且流式仍在进行 → F2(b) 置标志不动基线
      work.streamingText.value = '${work.streamingText.value}回收期间的追加行\n';
      await tester.pump();
      await tester.pumpAndSettle();
      expect(scrollable.position.pixels, pxRecycled, reason: 'F2(b):回收态无补偿,pixels 不变');
      // 拉回窗口内:流式行再物化
      scrollable.position.jumpTo(160);
      await tester.pump();
      // 再入后下一次 flush:F2(c) 重建基线放弃本帧补偿 → 无 +整行高 跳变
      // (旧实现基线已写 null,此处 dH=+整行高,jumpTo(160+H) 猛跳整屏)
      work.streamingText.value = '${work.streamingText.value}再入后的追加行\n';
      await tester.pump();
      await tester.pumpAndSettle();
      // F2(c) 拍板语义 = 防整行高单帧跳变,不是钉死像素:jumpTo(160) 物化流
      // 式行时,SDK 对 reverse SliverList 估算高度的自动校正(scrollOffsetCorrection,
      // 前一 flush 追加行未计入估算链)带来单行级残余位移(实测 +22px),与补
      // 偿注入无关(插桩实证:jumpTo 帧补偿回调未执行,flush 帧走 F2(c) 重建
      // 基线分支 after=440 放弃 dH)。断言按标题语义取半行界:残余位移 < 半行,
      // 旧 bug 的 +整行高(dH=+440)依然会被抓住。
      final rowH = tester
          .getRect(find.byWidgetPredicate((w) => w.runtimeType.toString() == '_StreamingRow'))
          .height;
      expect((scrollable.position.pixels - 160).abs(), lessThan(rowH / 2),
          reason: 'F2(c):再入首帧重建基线放弃补偿,单帧位移 < 半行(无 |Δpixels|>=整行高 单帧跳变)');
    });

    testWidgets('㉒ 交接负 dH 分支保留:浮游态下流式结束 → 负向补偿拉回视口', (tester) async {
      final scrollable = await pumpScrollable(tester);
      scrollable.position.jumpTo(160); // 浮游态(_bottomMode=true)
      await tester.pump();
      work.streamingText.value = '流式交接验证正文行\n' * 12;
      await tester.pump();
      await tester.pumpAndSettle();
      final pxAfterGrow = scrollable.position.pixels;
      expect(pxAfterGrow, greaterThan(160 + kWorkBottomEpsilon), reason: '前置:正向补偿已执行');
      // 流式结束(durable 交接:streamingText 清空 → 流式行 H→0)
      work.streamingText.value = '';
      await tester.pump();
      await tester.pumpAndSettle();
      expect(scrollable.position.pixels, closeTo(160, 2.0),
          reason: 'F2(a):交接负 dH(-H)分支保留,视口拉回原位(几何窗口内)');
    });
  });

  group('B4-1 F7 刻度锚行 seq 稳定键(workRailTurnGroups 寻址)', () {
    WorkItem seqIt(String key, String kind, int seq, {String text = ''}) =>
        WorkItem(key: key, kind: kind, text: text, seq: seq);
    double h(String key) => 100; // 均一高度,断言按行数求和

    test('㉓ durable 行 seq 随组带出;seq=null 回退分量;模拟 loadOlder 重编 key 后按 seq 仍命中原回合', () {
      // durable 回合:user(seq=7)+wrapper(startSeq=8)+answer(seq=9) → 锚 seq=7
      final one = workRailTurnGroups([
        seqIt('k3', 'user', 7),
        seqIt('w1', 'turnGroup', 8),
        seqIt('a1', 'assistant', 9),
      ], '', h);
      expect(one, [(300.0, 'k3', 7)], reason: 'F7:锚行 seq 随 groups 带出');
      // pending 行(seq=null)/echo 行(seq=-1)→ 分量 -1,调用方回退 key 寻址
      final neg = workRailTurnGroups([
        WorkItem(key: 'pending-r1', kind: 'user', text: 'x'),
        WorkItem(key: 'k9', kind: 'user', text: 'y', seq: -1),
      ], '', h);
      expect(neg, [(200.0, 'pending-r1', -1)], reason: '连发合并锚取首行;seq null → -1(key 兜底)');
      // 纯流式特例:('__streaming__', -1) → key 特判路径
      expect(workRailTurnGroups(const [], '流式输出', h), [(100.0, '__streaming__', -1)]);

      // 模拟 loadOlder 头部插入 → _refold 全量重编 'kN' key(work_store nk()
      // 从 0 重编):原回合 user 行旧 key 'k3' 在新代被"补历史回合2"的
      // assistant 行占用(1.4c 根因:旧 key 漂移命中另一行);seq=7 稳定不变。
      final older = [
        seqIt('k0', 'user', 3),
        seqIt('k1', 'assistant', 4), // 补历史回合 1
        seqIt('k2', 'user', 5),
        seqIt('k3', 'assistant', 6), // 补历史回合 2 —— key 与旧代原回合 user 行撞名!
        seqIt('k60', 'user', 7), // 原回合 user 行:key 被重编成 k60,seq 不变
        seqIt('w2', 'turnGroup', 8),
        seqIt('a2', 'assistant', 9),
      ];
      final groups2 = workRailTurnGroups(older, '', h);
      final hitBySeq = older.indexWhere((it) => (it.seq ?? -1) == 7);
      final hitByKey = older.indexWhere((it) => it.key == 'k3');
      expect(hitBySeq, 4, reason: 'F7:重编 key 后按 seq 寻址仍命中原回合锚行');
      expect(hitByKey, 3, reason: '旧行为对照:旧 key k3 漂移命中另一行(1.4c"跳错回合"根因)');
      expect(groups2[2], (300.0, 'k60', 7), reason: '新代 groups 的锚 seq 与旧代定位表写入值一致');
    });

    test('㉔ 头部遗留段锚行:turnwrap 带 startSeq(durable 稳定);synthetic seq=-1 走 key 兜底', () {
      // 遗留段段首 = turnwrap 行(seq=g.startSeq=42,稳定)
      final lead = workRailTurnGroups([
        seqIt('wrap-t1', 'turnGroup', 42),
        seqIt('tl0', 'tool', 43),
        seqIt('k5', 'user', 44),
      ], '', h);
      expect(lead, [(200.0, 'wrap-t1', 42), (100.0, 'k5', 44)],
          reason: '遗留段锚取段首行,seq=startSeq(durable 稳定)');
      // synthetic 组(startSeq=-1)→ seq=-1 → 调用方回退 key(turnwrap key 稳定)
      final synthetic = workRailTurnGroups([
        WorkItem(key: 'wrap-t-1', kind: 'turnGroup', seq: -1),
        seqIt('k7', 'user', 50),
      ], '', h);
      expect(synthetic, [(100.0, 'wrap-t-1', -1), (100.0, 'k7', 50)],
          reason: 'escalation jump-2:seq<0 回退 key 寻址兜底');
    });
  });

  group('B4-1 F6 估计公式补漏(estimateJumpPixels 双侧 padding + history-end 行)', () {
    test('㉕ 顶部端 padding 计入;history-end 常数使最旧端收敛满滚 clamp', () {
      // F6(b):vertical:8 双侧计入 → 三行各 100 视口 300:8+300+8-300+16 = 32
      expect(
        estimateJumpPixels(
          builderHeights: [100, 100, 100],
          targetBuilderIndex: 2,
          viewportExtent: 300,
          maxScrollExtent: 400,
        ),
        32.0,
      );
      // F6(a):'history-end' 行(48px 常数)计入 builder 序最旧端——目标行上端
      // 估计覆盖到列表最顶,target 超 max 被 clamp 满滚(总高 8+248+8=264,
      // 视口 200 → 真实 max=64;无修正时 target=64-8-48-8+... 系统性偏小)
      expect(
        estimateJumpPixels(
          builderHeights: [100, 100, kWorkHistoryEndRowEst],
          targetBuilderIndex: 2,
          viewportExtent: 200,
          maxScrollExtent: 64,
        ),
        64.0,
        reason: 'F6(a):最旧端目标与 maxScrollExtent 端点对齐(clamp 满滚不动点)',
      );
      // 最新端(贴底)不受影响:仍收敛 0
      expect(
        estimateJumpPixels(
          builderHeights: [100, 100, 100],
          targetBuilderIndex: 0,
          viewportExtent: 300,
          maxScrollExtent: 400,
        ),
        0.0,
      );
    });
  });

  group('B4-4 F10 折叠锚定钉回(workAnchoredJumpTarget 单分支)', () {
    test('㉖ 钉回:展开 pixels+H(fold 例 1 复刻)、收起 pixels−H(fold 例 3 复刻)', () {
      // 展开大组:dyBefore=400,展开量 H=500 → dyAfter=400−500=−100(旧三分支
      // 判 dyAfter<0 落贴顶,点击行被甩到视口顶跳 400px);单分支钉回 =
      // pixels + (dyBefore − dyAfter) = pixels + 500,点击行钉回 400。
      expect(workAnchoredJumpTarget(pixels: 1200, dyBefore: 400, dyAfter: -100, maxScrollExtent: 3000), 1700.0,
          reason: 'F10:dyAfter<0 不再贴顶,一律钉回(dyBefore−dyAfter 实测差=ΔH)');
      // 收起:dyBefore=200,H=500 → dyAfter=700(旧实现 headH 过期快照使判定
      // 失败、贴顶甩走);钉回 = pixels − 500。
      expect(workAnchoredJumpTarget(pixels: 1000, dyBefore: 200, dyAfter: 700, maxScrollExtent: 3000), 500.0,
          reason: 'F10:收起对称收回,负 Δ 不再误判贴顶');
    });

    test('㉗ clamp 上界:展开量超过上方旧端余量时贴 maxScrollExtent', () {
      // pixels=1000 离最旧端(max=1400)只剩 400,展开 500 → 理想钉回 1500
      // 超 max → 贴 max(上方被推出,行尽量钉,Flutter 默认行为同)。
      expect(workAnchoredJumpTarget(pixels: 1000, dyBefore: 400, dyAfter: -100, maxScrollExtent: 1400), 1400.0,
          reason: 'F10:上界 clamp——上方旧端空间不足以钉回时贴 maxScrollExtent');
      // maxScrollExtent=0 防负(与 estimateJumpPixels 同款,clamp 断言要求上界≥0)
      expect(workAnchoredJumpTarget(pixels: 0, dyBefore: 100, dyAfter: -200, maxScrollExtent: 0), 0.0);
    });

    test('㉘ clamp 下界:收起量超过 pixels(更新端内容不足以填满视口)时贴 0', () {
      // 收起 500 但 pixels 只有 120 → 理想钉回 −380 越过最新端 → 贴 0
      // (reverse 语义 0=视觉底;内容不足以填满视口时点击行物理上钉不回,
      // 贴底是唯一正确解,fold 报告方案 1 边界报备)。
      expect(workAnchoredJumpTarget(pixels: 120, dyBefore: 150, dyAfter: 650, maxScrollExtent: 300), 0.0,
          reason: 'F10:下界 clamp——收起后视口钉不回原位,贴视觉底(reverse 0 端)');
    });

    test('㉙ 零差 no-op:dyBefore==dyAfter → target==pixels,调用方 0.5 阈值不写视口', () {
      final t = workAnchoredJumpTarget(pixels: 640, dyBefore: 220, dyAfter: 220, maxScrollExtent: 3000);
      expect(t, 640.0, reason: '内容无变化(如非首行折叠键)→ 目标即现值');
      expect((t - 640).abs() > 0.5, isFalse, reason: '调用方 |p2−pixels|>0.5 才 jumpTo,零差 no-op');
    });
  });

  // ══ B5-1 甲组(G1-G4,bugfix5-chain 报告拍板)════════════════════════════════
  // G1 数据分流:chunk 按 type 分道(text-delta→正文 / reasoning-delta→思维链,
  // String 与无 type 字段兜底进正文,未知 type 维持 text/delta 兜底);
  // G3 start 语义拆开(同 turn 正文保留等 end→tail 同帧交换、思维链清空回占
  // 位;turn 变化双清防跨回合残留);T3 残留防护与 tail 双清;G4 守卫见
  // widget 用例。全部走 store feedFrameForTest 正常分发路径(同 work_fold_test
  // 配置),终值断言用 end 帧同步 flush 触发,不依赖 50ms Timer 时序。
  group('B5-1 G1 chunk 分道(store 端到端)', () {
    setUp(() {
      work.sendSinkForTest = (_) {};
      work.subscribe('S');
    });

    void streamFrame(Map<String, dynamic> frame) =>
        work.feedFrameForTest({'type': 'stream_frame', 'sessionId': 'S', 'frame': frame});

    void runStream(List<Object> chunks, {int turn = 1}) {
      streamFrame({'type': 'start', 'attemptId': 'm', 'revision': 1, 'turn': turn, 'step': 1});
      for (final c in chunks) {
        streamFrame({'type': 'chunk', 'chunk': c});
      }
      streamFrame({'type': 'end'});
    }

    test('① 分道主路:text-delta 进正文缓冲,reasoning-delta 进思维链缓冲', () {
      runStream([
        {'type': 'text-delta', 'text': '正文段一'},
        {'type': 'reasoning-delta', 'text': '思维链段一'},
        {'type': 'text-delta', 'text': '正文段二'},
      ]);
      expect(work.streamingText.value, '正文段一正文段二', reason: 'G1:text-delta 分道进正文');
      expect(work.streamingReasoning.value, '思维链段一',
          reason: 'G1:reasoning-delta 分道进思维链——旧实现按字段取值混进正文直出');
    });

    test('② 兼容兜底:String chunk 与无 type 字段的 Map chunk 进正文(旧宿主)', () {
      runStream([
        '裸字符串增量',
        {'text': '无type字段文本'},
        {'delta': 'delta字段文本'},
      ]);
      expect(work.streamingText.value, '裸字符串增量无type字段文本delta字段文本',
          reason: 'G1:chunk is String 或 Map 无 type 字段 → 正文兜底(旧宿主/mock 流兼容)');
      expect(work.streamingReasoning.value, '');
    });

    test('③ 未知 type 维持 text/delta 兜底;控制帧(无 text/delta)两路都不动', () {
      runStream([
        {'type': 'block-start', 'index': 0},
        {'type': 'unknown-future-type', 'text': '未来类型文本'},
        {'type': 'block-end', 'index': 0},
        {'type': 'tool-call-delta', 'argumentsDelta': '{"x":1}'},
      ]);
      expect(work.streamingText.value, '未来类型文本',
          reason: 'G1:未知 type 宽容兜底(现状延续);block-start/end、tool-call-delta 顶层无 text/delta → 空串');
      expect(work.streamingReasoning.value, '');
    });

    test('④ reasoning-delta 只认 text 字段(delta 字段非其契约,不认)', () {
      runStream([
        {'type': 'reasoning-delta', 'delta': '不该被认'},
      ]);
      expect(work.streamingText.value, '');
      expect(work.streamingReasoning.value, '', reason: 'G1:reasoning-delta 的载荷字段是 text;dsh-llm types.ts:502');
    });
  });

  group('B5-1 G3 start 语义拆开(正文保留 + turn 变化双清 + 思维链清)', () {
    setUp(() {
      work.sendSinkForTest = (_) {};
      work.subscribe('S');
    });

    void streamFrame(Map<String, dynamic> frame) =>
        work.feedFrameForTest({'type': 'stream_frame', 'sessionId': 'S', 'frame': frame});

    void feedStart(int turn) =>
        streamFrame({'type': 'start', 'attemptId': 'm', 'revision': 1, 'turn': turn, 'step': 1});

    test('⑤ 同 turn step 边界 start:正文保留(等 end→tail 同帧交换),思维链先归档再清', () {
      feedStart(1);
      streamFrame({'type': 'chunk', 'chunk': {'type': 'text-delta', 'text': '第一段叙述'}});
      streamFrame({'type': 'chunk', 'chunk': {'type': 'reasoning-delta', 'text': '思维链A'}});
      streamFrame({'type': 'end'}); // 同步 flush
      expect(work.streamingText.value, '第一段叙述');
      expect(work.streamingReasoning.value, '思维链A');
      // step 2 开始(tail 400ms 未到的典型窗口):
      feedStart(1);
      expect(work.streamingText.value, '第一段叙述',
          reason: 'G3:start 同 turn 不清正文——step 边界流式行不再整行消失(T1 消失#B 消除)');
      expect(work.streamingReasoning.value, '',
          reason: 'G3:start 清思维链段(需求3:白块已删,思考流出口在折叠头/展开区)');
      // 需求3:清空改为先归档再清——step 边界的段不丢,journal 缺该回合
      // reasoning 时由 _refold 兜底并入组(key = `<sid>:t<turn>`)。
      expect(work.debugLiveReasoningByTurn['S:t1'], '思维链A',
          reason: '需求3:start 清空前先归档——step 边界思维链段转入归档 map');
    });

    test('⑥ turn 变化 start:连正文一起双清(新回合不叠上一回合正文)', () {
      feedStart(1);
      streamFrame({'type': 'chunk', 'chunk': {'type': 'text-delta', 'text': '上一回合正文'}});
      streamFrame({'type': 'end'});
      feedStart(2);
      expect(work.streamingText.value, '', reason: 'G3:turn 变化双清——防跨 turn 残留');
      expect(work.streamingReasoning.value, '');
      // 需求3:无思维链段时归档 no-op,不产生新键(store 是跨用例单例,不判
      // isEmpty——上一用例可能留有本会话条目)。
      expect(work.debugLiveReasoningByTurn.containsKey('S:t2'), isFalse,
          reason: '需求3:归档 no-op——streamingReasoning 为空时不写 map');
    });

    test('⑦ _liveTurn 已被 durable turn/end 清出后再 start:正文一并清(交接兜底)', () {
      feedStart(1);
      streamFrame({'type': 'chunk', 'chunk': {'type': 'text-delta', 'text': '回合尾巴'}});
      streamFrame({'type': 'end'});
      // durable turn/end fold 清 _liveTurn(store :1596 语义)——旧回合已结束,
      // 新回合 start 在 tail 交接前到达:
      work.debugIngestEventForTest({
        'type': 'turn/end',
        'seq': 5,
        'time': 1,
        'data': {'turn': 1, 'reason': {'kind': 'completed'}},
      });
      feedStart(2);
      expect(work.streamingText.value, '',
          reason: 'G3:上一 turn 已结束(_liveTurn 清出)→ start 视为 turn 变化,双清');
      expect(work.streamingReasoning.value, '');
    });

    test('⑧ tail clear 双清:history_page ack 兜底路径也清思维链(G1/T3)', () async {
      // history_page 回空 ack(data 非 null)→ _refold + 双清(同帧交换端点)
      work.sendSinkForTest = (frame) {
        if (frame['type'] == 'history_page') {
          work.feedFrameForTest({'type': 'work_ack', 'reqId': frame['reqId'], 'ok': true, 'data': {'events': []}});
        }
      };
      feedStart(1);
      streamFrame({'type': 'chunk', 'chunk': {'type': 'text-delta', 'text': '交接前正文'}});
      streamFrame({'type': 'chunk', 'chunk': {'type': 'reasoning-delta', 'text': '交接前思维链'}});
      streamFrame({'type': 'end'}); // 同步 flush + 挂 400ms tail refresh
      expect(work.streamingText.value, '交接前正文');
      expect(work.streamingReasoning.value, '交接前思维链');
      await Future<void>.delayed(const Duration(milliseconds: 480)); // 400ms debounce 到期
      expect(work.streamingText.value, '',
          reason: 'G1:_refreshTail clear 双清——正文与 durable note 同帧交接(G3 的交接端点)');
      expect(work.streamingReasoning.value, '',
          reason: 'G1:思维链段同帧清空(需求3:思考流出口在折叠组,不再有占位行)');
      // 需求3:双清前先归档——journal 缺 reasoning 的回合由 _refold 兜底并入。
      expect(work.debugLiveReasoningByTurn['S:t1'], '交接前思维链',
          reason: '需求3:tail 双清前先归档(turn 边界抢救)');
    });
  });

  group('B5-1 G4 start 清空帧守卫(浮游态不写视口;end 交接语义保留)', () {
    Future<ScrollableState> pumpScrollable(WidgetTester tester) async {
      await pumpApp(tester);
      work.subscribe('S');
      await tester.pump();
      injectScrollableContent();
      await tester.pumpAndSettle();
      return tester.state<ScrollableState>(find.byType(Scrollable).first);
    }

    testWidgets('⑨ start 清空帧(after==null 且 agentRunning)放弃该帧 dH;重现帧重建基线', (tester) async {
      final scrollable = await pumpScrollable(tester);
      scrollable.position.jumpTo(160); // 浮游态(_bottomMode=true)
      await tester.pump();
      // 建立流式行基线(正文非空→行挂载,dH 正向补偿同 ㉒ 前置)
      work.agentRunning.value = true; // start 已发生(帧侧语义在 store 用例覆盖)
      work.streamingText.value = '守卫用例正文行\n' * 12;
      await tester.pumpAndSettle();
      final px1 = scrollable.position.pixels;
      expect(px1, greaterThan(160 + kWorkBottomEpsilon), reason: '前置:正向补偿已执行(基线=行高)');
      // start 清空帧:text 清空(纯思维链 step 正文也空的结构性消失)且 end 未
      // 发生(agentRunning 仍 true)。旧实现:after=null → dH=−H1 → 浮游态
      // jumpTo(px1−H1) 甩回 160;G4:清基线直接 return,视口不动。
      work.streamingText.value = '';
      await tester.pump();
      await tester.pumpAndSettle();
      expect(scrollable.position.pixels, px1,
          reason: 'G4:start 清空帧放弃该帧 dH——浮游态不再吃到 −整行高 jumpTo');
      // 需求3:白块(_ReasoningSection)已拔除——纯思维链流入不再重现流式行
      // (行存在只看正文),折叠头提示才是思考流的出口。after==null 且
      // agentRunning==true → G4 守卫清基线,视口零写入。
      work.streamingReasoning.value = '重现帧思维链内容\n' * 3;
      await tester.pump();
      await tester.pumpAndSettle();
      expect(scrollable.position.pixels, px1,
          reason: '需求3:纯思维链流入不重现流式行(行存在只看正文),视口零写入');
    });

    testWidgets('⑩ end 交接(agentRunning=false)不走守卫:负 dH 补偿语义保留', (tester) async {
      final scrollable = await pumpScrollable(tester);
      scrollable.position.jumpTo(160);
      await tester.pump();
      work.agentRunning.value = true;
      work.streamingText.value = '交接语义保留正文行\n' * 12;
      await tester.pumpAndSettle();
      final pxAfterGrow = scrollable.position.pixels;
      expect(pxAfterGrow, greaterThan(160 + kWorkBottomEpsilon));
      // end 交接:store end 分支 agentRunning 先置 false 再 tail clear——G4
      // 守卫不命中(agentRunning==false),B5/F2(a) 负 dH 分支保留
      work.agentRunning.value = false;
      work.streamingText.value = '';
      await tester.pump();
      await tester.pumpAndSettle();
      expect(scrollable.position.pixels, closeTo(160, 2.0),
          reason: 'G4:守卫只拦 start 清空帧——end 交接负 dH(拉回原位)语义不变');
    });
  });

  // ══ B5-2 乙组(G5/G6,bugfix5-design 报告拍板)═══════════════════════════════
  // G5 锚行实测终验(两阶段定位):估计链落点带 farEndPadding 结构偏移(盒顶
  // 相对 24px)且锚行 est 误差不可自愈 → 终验按 RenderObject 实测钉回 16px;
  // G6(a) 抓定位条作废在飞跳转;G6(b) est 剔 '__streaming__' 与 >3× 离群;
  // G6(c) 高度缓存稳定键(kN 连号键移除)+ 换代不清表。纯函数直测;widget
  // 用例经 dynamic 调 debug*ForTest 观测钩子读私有 State(私有类无法静态引用)。
  group('B5-2 G6(b) est 剔离群(workRailHeightsEstimate)', () {
    test('㉚ 剔除 __streaming__ 与 >3× 均值离群行;空表回缺省 80', () {
      expect(workRailHeightsEstimate({}), 80.0, reason: 'G6(b):空表缺省 80(旧实现一致)');
      // '__streaming__'(流式行可达数千 px)不参与均值(E2 系统性高估消除)
      expect(
        workRailHeightsEstimate({'__streaming__': 5000.0, 's1': 100.0, 's2': 100.0, 's3': 100.0}),
        100.0,
        reason: 'G6(b):流式行高度不进均值',
      );
      // >3× 均值的离群行(折叠展开大行)剔除(escalation 3 拍板选剔除):
      // 一次均值 (400+900)/5=260,3×=780 < 900 → 剔除 → 100
      expect(
        workRailHeightsEstimate({'s1': 100.0, 's2': 100.0, 's3': 100.0, 's4': 100.0, 'turnwrap-t9': 900.0}),
        100.0,
        reason: 'G6(b):>3× 均值离群行剔除,均值不再随展开大行漂移',
      );
      // 极值表两遍均值自洽(全表 >3× 均值在正数域不可达,防御分支不触发)
      expect(workRailHeightsEstimate({'a': 1000.0, 'b': 2000.0}), closeTo(1500.0, 0.001));
    });
  });

  group('B5-2 G6(c) 高度缓存稳定键(workRowHeightKey)', () {
    test('㉛ durable 行 s<seq>;turnwrap/cmd/pending 原样;echo 行按换代代号命名空间隔离', () {
      expect(workRowHeightKey(WorkItem(key: 'k3', kind: 'user', seq: 7), 0), 's7',
          reason: 'G6(c):durable 行稳定键(WorkItem.seq 与 F7 寻址同源)');
      expect(workRowHeightKey(WorkItem(key: 'turnwrap-t1', kind: 'turnGroup', seq: 8), 0), 'turnwrap-t1',
          reason: 'G6(c):turnwrap 键本就稳定,照用');
      expect(workRowHeightKey(WorkItem(key: 'cmd-x', kind: 'command', seq: 9), 0), 'cmd-x',
          reason: 'G6(c):cmd 键本就稳定,照用');
      expect(workRowHeightKey(WorkItem(key: 'pending-r1', kind: 'user'), 0), 'pending-r1',
          reason: 'G6(c):pending 行短命键维持');
      // echo 行(seq<0):kN 源每次换代从 0 重编 → 以代号命名空间隔离,
      // "同 key 不同行"错位源移除(kN 连号键彻底移除)
      expect(workRowHeightKey(WorkItem(key: 'k5', kind: 'tool', seq: -1), 0), 'e0-k5');
      expect(workRowHeightKey(WorkItem(key: 'k5', kind: 'tool', seq: -1), 2), 'e2-k5');
      expect(workRowHeightKey(WorkItem(key: 'k5', kind: 'tool', seq: -1), 0),
          isNot(workRowHeightKey(WorkItem(key: 'k5', kind: 'assistant', seq: -1), 1)),
          reason: 'G6(c):同 kN 槽位不同代/不同行,键必不同');
    });
  });

  group('B5-2 G5 锚行实测终验 + G6(c) 换代落点稳定(widget)', () {
    /// 35 个回合(每回合 user 短行 + assistant 短行),tick 5 的 user 行为
    /// 超长文本(真实高度 ≫ 短行,>3× 均值 → G6(b) 剔出 est,估计保持精确)。
    /// 事件形态按真实宿主:每回合 turn/start+turn/end 包裹 assistant——裸
    /// assistant 流(无 turn 标记)在 store 的 Tail assembly 语义下 loose 行
    /// 集中尾部 flush(非逐事件时序),会压成 1 回合;turn 包裹才是逐回合
    /// 交替的真实形态(诊断 D2/D4 实证)。seq 布局 user=4i/start=4i+1/
    /// assistant=4i+2/end=4i+3,tick 5 锚 = user seq=20。
    void injectJumpScenario() {
      for (var i = 0; i < 35; i++) {
        final text = i == 5 ? '目标锚行超长内容用于撑出真实高度 ' * 40 : '普通回合文本 $i';
        work.debugIngestEventForTest(userEvent(i * 4, text, 'ru$i'));
        ingest(i * 4 + 1, 'turn/start', {'turn': i + 1});
        ingest(i * 4 + 2, 'assistant/message', {
          'message': {'content': [
            {'type': 'text', 'text': '回复 $i'}
          ]},
          'turn': i + 1, // data 层 turn 标记(work_store :1547 读 map['turn'])
        });
        ingest(i * 4 + 3, 'turn/end', {'turn': i + 1, 'reason': {'kind': 'completed'}});
      }
    }

    Future<ScrollableState> pumpJumpScenario(WidgetTester tester) async {
      await pumpApp(tester);
      work.subscribe('S');
      await tester.pump();
      injectJumpScenario();
      await tester.pumpAndSettle();
      return tester.state<ScrollableState>(find.byType(Scrollable).first);
    }

    /// 前缀预热:分步扫过 [0, 锚行顶缘下方](不到最旧端,避开近 max 的
    /// loadOlder 触发带),让 tick 5 前缀全部行物化并上报实测高度。此后跳转
    /// 估计链无 est 缺省行、落点 = 结构精确值(盒顶相对 24px),终验判据
    /// (16px±0.5)只能由 G5 实测修正满足——用例与拍板验收意图一致且确定
    /// (冷 est 变体的落点受未物化行真实高度分布支配,带外时拍板即交回估计
    /// 链,不可作确定性断言)。
    Future<void> warmPrefix(WidgetTester tester, ScrollableState scrollable) async {
      for (var p = 0.0; p < scrollable.position.maxScrollExtent - 300; p += 500) {
        scrollable.position.jumpTo(p);
        await tester.pumpAndSettle();
      }
      scrollable.position.jumpTo(0);
      await tester.pumpAndSettle();
    }

    /// 定位条拖到第 tickIndex 颗刻度松手(起点取目标带下方数颗保证位移超
    /// slop 被命中层认领,终点 = 目标带中线)。命中带默认贴左(inset 32),
    /// 取样点距左缘 42 落在 36 宽带 [32,68] 内(railHitX 按侧别取坐标)。
    Future<void> railJumpToTick(WidgetTester tester, int tickIndex, int tickCount) async {
      final listRect = tester.getRect(find.byType(ListView));
      final railH = listRect.height - 16.0; // 命中层 Positioned(top:8,bottom:8)
      final tickH = railH / tickCount;
      final startY = (tickIndex + 4) * tickH;
      final endY = tickIndex * tickH + tickH / 2;
      final g = await tester.startGesture(Offset(railHitX(listRect), listRect.top + 8 + startY));
      await tester.pump();
      await g.moveBy(Offset(0, endY - startY));
      await tester.pump();
      await g.up();
      await tester.pumpAndSettle();
    }

    /// tick 5 锚行(_MeasuredRow 盒顶)相对视口盒顶的距离。
    double anchorTopGap(WidgetTester tester) {
      final anchor = find.ancestor(
        of: find.textContaining('目标锚行超长内容'),
        matching: find.byWidgetPredicate((w) => w.runtimeType.toString() == '_MeasuredRow'),
      );
      expect(anchor, findsOneWidget);
      return tester.getRect(anchor).top - tester.getRect(find.byType(ListView)).top;
    }

    State chatState(WidgetTester tester) =>
        tester.state<State>(find.byWidgetPredicate((w) => w.runtimeType.toString() == '_ChatView'));

    testWidgets('㉜ 终验钉位:锚行顶缘==16px±0.5(估计链自洽落点=结构 24px,断言只能由终验满足)', (tester) async {
      final scrollable = await pumpJumpScenario(tester);
      expect(scrollable.position.maxScrollExtent, greaterThan(600), reason: '前置:内容可滚,落点不受 clamp 干扰');
      await warmPrefix(tester, scrollable);
      await railJumpToTick(tester, 5, 35);
      expect(anchorTopGap(tester), closeTo(16, 0.5),
          reason: 'G5:终验实测钉位——估计链自洽落点(盒顶相对 24px,farEndPadding 结构偏移)≠视觉到位,16px 判据只能由实测修正满足');
    });

    testWidgets('㉝ 换代(items 换实例)后同刻度重跳落点不变——G6(c) 稳定键保留联动终验', (tester) async {
      final scrollable = await pumpJumpScenario(tester);
      await warmPrefix(tester, scrollable);
      await railJumpToTick(tester, 5, 35);
      expect(anchorTopGap(tester), closeTo(16, 0.5), reason: '前置:首跳终验钉位');
      // 最新端追加一回合 → _refold 换实例(旧行为:实例键全清 → 缓存只剩重建
      // 行,重跳落点漂移;G6(c):稳定键保留)。新行未物化只带单行 est 级残差,
      // 落点仍在物化带内,由终验吸收。
      work.debugIngestEventForTest(userEvent(500, '换代用最新端新消息', 'r500'));
      await tester.pumpAndSettle();
      await railJumpToTick(tester, 5, 36);
      expect(anchorTopGap(tester), closeTo(16, 0.5),
          reason: 'G6(c)+G5:换代不清稳定键,重跳落点仍钉 16px(design §5.5 验收:两种前置落点差 ≤2px)');
    });

    testWidgets('㉞ loadOlder 换代:稳定键不清、echo 键随代灭、kN 键不存在', (tester) async {
      await pumpApp(tester);
      work.subscribe('S');
      await tester.pump();
      for (var i = 0; i < 10; i++) {
        work.debugIngestEventForTest(userEvent(i, '缓存键稳定验证 $i ' * 6, 'rk$i'));
      }
      // echo 行(seq<0 → 'e<gen>-kN' 命名空间键;work_store :1477/:1487 入 rows 渲染)
      work.debugIngestEventForTest({
        'type': 'user/message',
        'seq': -1,
        'time': 1,
        'data': {
          'content': [
            {'type': 'text', 'text': 'echo 行内容'}
          ],
          'source': {'kind': 'user'},
          'role': 'user',
        },
      });
      await tester.pumpAndSettle();
      final state = chatState(tester);
      final before = Map<String, double>.of((state as dynamic).debugHeightsForTest() as Map<String, double>);
      expect(before.keys.where((k) => k.startsWith('s')), isNotEmpty, reason: '前置:durable 行稳定键已采集');
      expect(before.keys.any((k) => k.startsWith('e')), isTrue, reason: '前置:echo 行命名空间键已采集');
      expect(before.keys.any((k) => RegExp(r'^k\d+$').hasMatch(k)), isFalse, reason: 'G6(c):kN 连号键彻底移除');
      // loadOlder 换代(head 插 5 条更旧事件 → items 换实例):旧行为实例键全清。
      // 前置 hasMoreHistory=true(store:1343 守卫,未置位时 loadOlder 直接 return);
      // 帧形状按真实宿主(bridge.ts handleHistoryPage):events 走 session_snapshot
      // 复用帧,ack 只带 ok——data.events 在 store 不参与折叠(诊断 D3 实证)。
      work.hasMoreHistory = true;
      work.sendSinkForTest = (frame) {
        if (frame['type'] == 'history_page') {
          final events = <Map<String, dynamic>>[];
          for (var j = 0; j < 5; j++) {
            events.add(userEvent(1000 + j, '补历史事件 $j ' * 8, 'ro$j'));
          }
          work.feedFrameForTest({
            'type': 'session_snapshot',
            'sessionId': 'S',
            'events': events,
            'hasMore': true,
          });
          work.feedFrameForTest({'type': 'work_ack', 'reqId': frame['reqId'], 'ok': true});
        }
      };
      await work.loadOlder();
      await tester.pumpAndSettle();
      final after = Map<String, double>.of((state as dynamic).debugHeightsForTest() as Map<String, double>);
      expect(after, isNotEmpty, reason: 'G6(c):换代不再全清(旧实现 items 换实例即 clear)');
      for (final e in before.entries) {
        if (e.key.startsWith('e')) {
          expect(after.containsKey(e.key), isFalse, reason: 'G6(c):echo 键随代灭(命名空间换代)');
        } else {
          expect(after[e.key], e.value, reason: 'G6(c):稳定键(${e.key})换代后保留且值不变');
        }
      }
      work.sendSinkForTest = null;
    });

    testWidgets('㉟ G6(a) 抓住定位条即作废在飞跳转(++_jumpSeq)', (tester) async {
      await pumpApp(tester);
      work.subscribe('S');
      await tester.pump();
      injectScrollableContent();
      await tester.pumpAndSettle();
      final state = chatState(tester);
      final before = (state as dynamic).debugJumpSeqForTest() as int;
      final listRect = tester.getRect(find.byType(ListView));
      // 抓住定位条(默认贴左,railHitX 距左缘 42;位移超 slop → 命中层认领)
      final g = await tester.startGesture(Offset(railHitX(listRect), listRect.center.dy));
      await tester.pump();
      await g.moveBy(const Offset(0, 30));
      await tester.pump();
      expect((state as dynamic).debugJumpSeqForTest(), before + 1,
          reason: 'G6(a):抓条 = 取消跳转意图,在飞收敛循环下一轮守卫即退出,不再抢回视口');
      await g.up();
      await tester.pumpAndSettle();
    });
  });

  // ══ B5-3/B5-4 丙组(G7/G8,bugfix5-fold2 报告拍板)═══════════════════════════
  // G7 防护三件:(a) clamp 截断量 > 视口高 → 放弃 jumpTo(阈值放弃,甩底白屏
  // 防护);(b) 预补偿/补偿两处 jumpTo 围 _jumpActive(loadOlder 护栏自动生效);
  // (c) 同帧多点防护 _anchoredPending(pending 期间第二次点击只 toggle)。
  // G8 预补偿+缓存:toggle 前 TextPainter 预排/缓存命中 → jumpTo(pixels±H_est),
  // postFrame 公式数学自动收敛 p2 = pixels0 + H_real(fold2 §2.2 验算,校正逻辑
  // 零改动)并写缓存。纯函数直测 + widget 端到端;展开缓存经 dynamic 调
  // debugExpandCacheForTest 观测钩子直读(私有 State 类无法静态引用,乙棒先例)。
  group('B5-4 G7(a) 阈值放弃判定(workAnchoredJumpAbandon)', () {
    testWidgets('㊱ 截断量 > 视口放弃、≤ 视口保留 F10 贴边;下界对称;零截断不放弃', (tester) async {
      // 上界:展开 500 但 max 只允许 +100 → 截断 400 > 视口 300 → 放弃
      expect(workAnchoredJumpAbandon(p2Target: 1100, p2Clamped: 700, viewportDimension: 300), isTrue,
          reason: 'G7(a):大截断 = maxScrollExtent 估计失真/补偿虚增,物理钉不回,放弃优于瞬移最旧端白屏');
      // 恰好等于视口 → 不放弃(边界归贴边语义保留)
      expect(workAnchoredJumpAbandon(p2Target: 1100, p2Clamped: 800, viewportDimension: 300), isFalse,
          reason: 'G7(a):截断 ≤ 视口保留 F10 贴底语义(收起贴底是唯一正确解)');
      expect(workAnchoredJumpAbandon(p2Target: 1000, p2Clamped: 800, viewportDimension: 300), isFalse);
      // 下界(收起,pixels < ΔH):p2Target = −100 → clamp 0 → 截断 100,
      // 视口 300 不放弃、视口 50 放弃(对称)
      expect(workAnchoredJumpAbandon(p2Target: -100, p2Clamped: 0, viewportDimension: 300), isFalse);
      expect(workAnchoredJumpAbandon(p2Target: -100, p2Clamped: 0, viewportDimension: 50), isTrue,
          reason: 'G7(a):下界截断对称判定');
      expect(workAnchoredJumpAbandon(p2Target: 500, p2Clamped: 500, viewportDimension: 300), isFalse,
          reason: 'G7(a):零截断(无 clamp 触碰)不放弃');
    });
  });

  group('B5-3 G8 展开区高度预排(纯函数;test 环境 Ahem 单行高 = fontSize)', () {
    testWidgets('㊲ _ToolRow 展开区:padding 14 + 11px 标签 + 12px×1.35 monospace 预排;空段跳过;宽度非法 null', (tester) async {
      // Ahem:无 height 行高 = fontSize;显式 height → 引擎取整到整像素
      // (12×1.35=16.2 → 16.0;实测 D1,TextPainter 与 SelectableText 同解析器
      // 同值——预排与渲染自洽正是 G8 的功能语义,期望按引擎实值写)。
      expect(
          workToolRowExpandHeight(
              argsText: 'ab', resultText: null, textWidth: 100, textScaler: TextScaler.noScaling),
          closeTo(14 + 11 + 16.0, 0.1),
          reason: 'G8:args 段 = 11px 标签行高 + monospace 同参预排');
      expect(
          workToolRowExpandHeight(
              argsText: 'a\nb', resultText: null, textWidth: 100, textScaler: TextScaler.noScaling),
          closeTo(14 + 11 + 32.0, 0.1),
          reason: 'G8:多行预排随行数线性(与 SelectableText 同参同宽)');
      expect(
          workToolRowExpandHeight(
              argsText: null, resultText: null, textWidth: 100, textScaler: TextScaler.noScaling),
          14.0,
          reason: 'G8:args/result 全空只剩展开 Container 垂直 padding 4+10');
      expect(
          workToolRowExpandHeight(
              argsText: 'ab', resultText: 'r', textWidth: 100, textScaler: TextScaler.noScaling),
          closeTo(14 + 11 + 16.0 + 6 + 11 + 16.0, 0.1),
          reason: 'G8:result 段 = SizedBox 6 + 标签 + 预排');
      expect(
          workToolRowExpandHeight(
              argsText: 'ab', resultText: null, textWidth: 0, textScaler: TextScaler.noScaling),
          isNull,
          reason: 'G8:宽度非法预排失败,调用方退化为现状(postFrame 校正兜底)');
    });

    testWidgets('㊳ _TurnGroupRow 展开区:tool 区 padding 8 恒在 + notes(展开态不限行) + tool 折叠态回调 + FileEditsCard 结构', (tester) async {
      // notes 8 行文本 → 展开态 maxLines: null 完整渲染 8 行(引擎取整
      // 12×1.4=16.8 → 17.0/行 → 136;预排与渲染同解析器,期望按引擎实值写);
      // tool 1 行(回调 30)
      expect(
        workTurnGroupExpandHeight(
          noteTexts: ['a\nb\nc\nd\ne\nf\ng\nh'],
          fileEditCount: 0,
          toolRowCount: 1,
          colWidth: 300,
          textScaler: TextScaler.noScaling,
          toolRowHeight: (_) => 30.0,
        ),
        closeTo(8 + 4 + 136.0 + 19.0 + 30, 0.1),
        reason: '展开态:notes 不限行完整渲染 8 行 + 「工具调用 1 次」标签行(6+11+2,Ahem 11px 单行) + tool 折叠态(需求3 两段式)',
      );
      // 需求3:思考小节——「思考 2 段」标签(6+11+2=19) + 2 段(各 4+17,
      // 12px×1.4 单行引擎取整 17);无 tool 行不加工具标签,tool 区 padding 8 恒在。
      expect(
        workTurnGroupExpandHeight(
          noteTexts: const [],
          reasoningTexts: ['思考一', '思考二'],
          fileEditCount: 0,
          toolRowCount: 0,
          colWidth: 300,
          textScaler: TextScaler.noScaling,
          toolRowHeight: (_) => 30.0,
        ),
        closeTo(8 + (6 + 11 + 2) + 2 * (4 + 17.0), 0.1),
        reason: '需求3:思考标签行 + 段预排(展开态 maxLines 200,单行时同旧公式)',
      );
      // 全空组:只剩 tool 区 Padding(8,0,8,8) 8px(展开空内容组,ΔH = 结构常数;
      // 需求3:无 reasoning/无 tool 行时不加任何小节标签)
      expect(
        workTurnGroupExpandHeight(
          noteTexts: const [],
          fileEditCount: 0,
          toolRowCount: 0,
          colWidth: 300,
          textScaler: TextScaler.noScaling,
          toolRowHeight: (_) => 30.0,
        ),
        closeTo(8, 0.1),
      );
      // fileEdits 5(>4):card = 16 + max(14, 12) + 4 + 4 行×(4+12) + 二级按钮
      // (4+max(14,11)) + border 2 = 118;全式 = 8(tool 区) + 118 + 4(外层下 padding)
      expect(
        workTurnGroupExpandHeight(
          noteTexts: const [],
          fileEditCount: 5,
          toolRowCount: 0,
          colWidth: 300,
          textScaler: TextScaler.noScaling,
          toolRowHeight: (_) => 30.0,
        ),
        closeTo(8 + (16 + 14 + 4 + 4 * 16 + 18 + 2) + 4, 0.1),
        reason: 'G8:FileEditsCard 结构展开(头行/4 文件行/二级按钮/border)',
      );
      // 非法宽度 → 预排失败
      expect(
        workTurnGroupExpandHeight(
          noteTexts: const [],
          fileEditCount: 0,
          toolRowCount: 0,
          colWidth: 0,
          textScaler: TextScaler.noScaling,
          toolRowHeight: (_) => 30.0,
        ),
        isNull,
      );
    });
  });

  group('B5-4/B5-3 G7(b) 围栏 + G7(c) 多点防护 + G8 预补偿收敛(widget)', () {
    // 空态(items 空)时树上的 first Scrollable 是 composer TextField 的——
    // ListView 还没渲染。因此 pumpScrollable 只负责起屏,ScrollableState
    // 必须在注入内容并 settle(真列表在树)后经 listScrollable 取。
    Future<void> pumpScrollable(WidgetTester tester) async {
      await pumpApp(tester);
      work.subscribe('S');
      await tester.pump();
    }

    ScrollableState listScrollable(WidgetTester tester) => tester.state<ScrollableState>(
        find.descendant(of: find.byType(ListView), matching: find.byType(Scrollable)).first);

    State chatState2(WidgetTester tester) =>
        tester.state<State>(find.byWidgetPredicate((w) => w.runtimeType.toString() == '_ChatView'));

    Map<String, double> expandCache(State chat) =>
        Map<String, double>.of((chat as dynamic).debugExpandCacheForTest() as Map<String, double>);

    Finder turnWrap() => find.byWidgetPredicate((w) => w.runtimeType.toString() == '_TurnGroupRow');

    /// 点折叠组头(组头 InkWell 恒在组盒顶部 0~30px):_TurnGroupRow finder 的
    /// RenderBox 是整组盒,展开态时 finder 中心落在展开区而非组头,tapAt 定点。
    Future<void> tapGroupHead(WidgetTester tester, Finder wrap) async {
      final r = tester.getRect(wrap);
      await tester.tapAt(Offset(r.left + r.width / 2, r.top + 15));
    }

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

    testWidgets('㊴ G7(b):最旧端贴底展开,折叠补偿 jumpTo 围 _jumpActive → didEndScroll 不误触 loadOlder', (tester) async {
      await pumpScrollable(tester);
      // 组在最旧端(事件序最前)+ 组下方 30 条 user 行撑 max
      ingest(100, 'turn/start', {'turn': 1});
      ingest(101, 'tool/call', toolCall('c1', 'grep', '{"pattern":"x"}'));
      ingest(102, 'tool/result', toolResult('c1', 'grep 完成'));
      ingest(103, 'assistant/message', note('围栏用例叙述一\n叙述二\n叙述三\n叙述四\n叙述五\n叙述六'));
      ingest(104, 'turn/end', {'turn': 1, 'reason': {'kind': 'completed'}});
      for (var i = 0; i < 30; i++) {
        work.debugIngestEventForTest(userEvent(200 + i, '最旧端围栏撑高第 $i 行 ' * 6, 'rg$i'));
      }
      await tester.pumpAndSettle();
      final scrollable = listScrollable(tester); // 注入 settle 后取真列表
      work.hasMoreHistory = true; // loadOlder 前置(真实 host 回 hasMore:true;store:1343 守卫)
      final frames = <Map<String, dynamic>>[];
      work.sendSinkForTest = (frame) {
        frames.add(frame); // 记账(sink 观测器;漏记则 historyReqs 恒 0)
        if (frame['type'] == 'history_page') {
          // 空页 ack(换代零头插,max 不变)+ hasMore:true 保持可再触发
          work.feedFrameForTest({
            'type': 'work_ack',
            'reqId': frame['reqId'],
            'ok': true,
            'hasMore': true,
            'data': {'events': const <Map<String, dynamic>>[]},
          });
        }
      };
      int historyReqs() =>
          frames.whereType<Map<String, dynamic>>().where((f) => f['type'] == 'history_page').length;
      // 手势滚到最旧端(惯性停底):ScrollEnd → loadOlder 正常触发 1 次
      // (用户滚动意图 = loadOlder 的正当语义,旧行为同,非本拍板拦截对象)。
      // reverse 列表手势映射:+dy(手指下滑) = pixels 增 = 向最旧端(D7b 实证;
      // 旧写法 -dy 是贴底端 overscroll,恒不动)。40 轮上限覆盖 30 条撑位行的
      // 总高(>6000px,600px/轮)。
      for (var i = 0; i < 40 && scrollable.position.maxScrollExtent - scrollable.position.pixels > 80; i++) {
        await tester.drag(find.byType(ListView), const Offset(0, 600));
        await tester.pumpAndSettle();
      }
      expect(scrollable.position.maxScrollExtent - scrollable.position.pixels, lessThan(80),
          reason: '前置:已滚到最旧端触发带');
      // 多轮 drag 每轮停底都会合法触发一次(loadingOlder 守卫串行化)——前置
      // 只要求"用户滚动确实触发了 loadOlder";护栏断言看的是展开前后的增量。
      final reqsBeforeExpand = historyReqs();
      expect(reqsBeforeExpand, greaterThanOrEqualTo(1),
          reason: '前置:用户滚到旧端 loadOlder 正常触发');
      // 贴底展开折叠行:预补偿与补偿两处 jumpTo 的 didEndScroll 都落在围栏内
      // ——无围栏(旧行为)时 max−pixels<80 命中,loadOlder 误触第 2/3 次。
      expect(turnWrap(), findsOneWidget);
      await tapGroupHead(tester, turnWrap());
      await tester.pumpAndSettle();
      expect(historyReqs(), reqsBeforeExpand,
          reason: 'G7(b):折叠补偿 jumpTo 围 _jumpActive,didEndScroll 的 loadOlder 护栏拦截——用户只是展开折叠行,没有滚动意图');
      // 展开补偿仍生效(组展开可见,既有 R4 语义不回退)
      expect(find.textContaining('叙述一'), findsWidgets, reason: 'R4:展开明细透出,防护不吞正常补偿');
      work.sendSinkForTest = null;
    });

    testWidgets('㊵ G8:预补偿(toggle 前 jumpTo)+ postFrame 收敛(pixels0+H_real)+ 缓存写入 + 收起对称', (tester) async {
      await pumpScrollable(tester);
      injectScrollableContent(); // 组 turn 1 在最新端(10 条 user 行在其前),贴底可见
      await tester.pumpAndSettle();
      final state = chatState2(tester);
      final scrollable = listScrollable(tester); // 注入 settle 后取真列表
      final px0 = scrollable.position.pixels; // 贴底 = 0
      expect(turnWrap(), findsOneWidget);
      // 展开:tap 同步段内预补偿 jumpTo 已执行(旧行为 pixels 不动)
      await tester.tap(turnWrap()); // 折叠态 finder 中心 = 组头
      final prePx = scrollable.position.pixels;
      expect(prePx, greaterThan(px0),
          reason: 'G8:预补偿——toggle 前 jumpTo(pixels+H_est) 已同步执行,F+1 帧即钉回画面(一帧闪烁消除)');
      await tester.pumpAndSettle();
      final cache = expandCache(state);
      expect(cache['t1'], isNotNull, reason: 'G8:postFrame 实测 ΔH 写入展开缓存');
      final hReal = cache['t1']!;
      expect(hReal, greaterThan(0));
      expect(scrollable.position.pixels, closeTo(px0 + hReal, 8),
          reason: 'G8:postFrame 公式收敛 p2 = pixels0 + H_real(fold2 §2.2 验算,预补偿与否终值恒等)');
      expect(prePx - px0, closeTo(hReal, 10),
          reason: 'G8:预排 H_est 与实测 H_real 同参同宽(TextPainter 与 SelectableText 同解析器),残差落入 postFrame 校正');
      // 收起:预排走缓存(零 TextPainter),终值对称收回 pixels0
      await tapGroupHead(tester, turnWrap());
      await tester.pumpAndSettle();
      expect(scrollable.position.pixels, closeTo(px0, 8),
          reason: 'G8:收起预补偿用缓存实测值,终值对称收回 pixels0');
      expect(expandCache(state)['t1'], hReal, reason: 'G8:收起实测 |ΔH| 同值,缓存不漂移');
    });

    testWidgets('㊶ G7(c):同帧双 tap(pending 窗口)只补偿一次,终值 = pixels0+HA+HB(旧行为叠加虚增 HB)', (tester) async {
      await pumpScrollable(tester);
      // 两组:组 A(turn 1)+组 B(turn 2)。撑位 user 行放组上方(items 头部,
      // 视觉更旧端;seq 必须小于 turn 事件——store 按 seq 排序,ingest 顺序
      // 不决定行序):撑位在组下方时,"贴底两组都可见"与"max ≥ HA+HB(补偿
      // 不触 clamp)"几何互斥(组 A 是内容顶行,内容超视口它必然先出带);
      // 撑位移到组上方后视口顶延伸出撑位,组 A 贴底可见且 max 有滚动余量,
      // 两约束同时成立——场景几何修正,断言语义不变。叙述 2 行(answer 气泡
      // 实测 ~100px,6 行时 ~202px,两组组区超视口、组 A 必出带,tapAt 落
      // AppBar——诊断 D8);1 条撑位(实测 ~390px)使 max ≥ HA+HB(补偿不触
      // clamp)且组 A 盒顶 ≈314 > 列表区顶 56,两组头都可点。
      for (var i = 0; i < 1; i++) {
        work.debugIngestEventForTest(userEvent(1 + i, '组上方撑位第 $i 行 ' * 40, 'rg$i'));
      }
      ingest(100, 'turn/start', {'turn': 1});
      ingest(101, 'tool/call', toolCall('ca', 'read', '{"path":"a"}'));
      ingest(102, 'tool/result', toolResult('ca', 'read 完成'));
      ingest(103, 'assistant/message', note('A叙述一\nA叙述二'));
      ingest(104, 'turn/end', {'turn': 1, 'reason': {'kind': 'completed'}});
      ingest(110, 'turn/start', {'turn': 2});
      ingest(111, 'tool/call', toolCall('cb', 'grep', '{"pattern":"b"}'));
      ingest(112, 'tool/result', toolResult('cb', 'grep 完成'));
      ingest(113, 'assistant/message', note('B叙述一\nB叙述二'));
      ingest(114, 'turn/end', {'turn': 2, 'reason': {'kind': 'completed'}});
      await tester.pumpAndSettle();
      final state = chatState2(tester);
      final scrollable = listScrollable(tester); // 注入 settle 后取真列表
      // 定位两组:视觉 top 小者 = 旧端组 A(turn 1),top 大者 = 组 B
      final wraps = turnWrap();
      expect(wraps, findsNWidgets(2));
      final r1 = tester.getRect(wraps.first);
      final r2 = tester.getRect(wraps.last);
      final wrapA = r1.top < r2.top ? wraps.first : wraps.last;
      final wrapB = r1.top < r2.top ? wraps.last : wraps.first;
      // 预读 HA/HB(各展开+收起一轮,缓存写入实测 ΔH;与端到端同链路)
      await tapGroupHead(tester, wrapA);
      await tester.pumpAndSettle();
      final hA = expandCache(state)['t1']!;
      expect(hA, greaterThan(0), reason: '前置:组 A 展开实测 ΔH 已入缓存');
      await tapGroupHead(tester, wrapA); // 收起(缓存命中预补偿)
      await tester.pumpAndSettle();
      await tapGroupHead(tester, wrapB);
      await tester.pumpAndSettle();
      final hB = expandCache(state)['t2']!;
      expect(hB, greaterThan(0), reason: '前置:组 B 展开实测 ΔH 已入缓存');
      await tapGroupHead(tester, wrapB); // 收起
      await tester.pumpAndSettle();
      final px0 = scrollable.position.pixels;
      // 同帧双 tap:tap A(预补偿缓存命中)→ tap B(pending 只 toggle 不补偿)
      // → 帧尾 P1 postFrame 以 S0→S2 全量 dyBefore−dyAfter 一次补齐 = px0+HA+HB。
      // 帧间隙 layout/paint 未跑,渲染树仍 S0,tapAt 旧坐标命中组 B。
      await tapGroupHead(tester, wrapA);
      await tapGroupHead(tester, wrapB);
      await tester.pumpAndSettle();
      expect(scrollable.position.pixels, closeTo(px0 + hA + hB, 12),
          reason: 'G7(c):pending 期间第二次点击不补偿,第一次 postFrame 全量补齐——旧行为 P2 叠加虚增(终值 px0+HA+2HB)被抓住');
    });
  });
}
