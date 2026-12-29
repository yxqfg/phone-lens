// 全局毛玻璃第一批(2026-12-11)：会话页固定层玻璃化的契约。
//
// 覆盖三类东西：
// 1. workGlassSurfaceAlpha：黑色底色，深浅主题同一档位（无 +0.42 补偿）；
// 2. AppBar 玻璃壳存在、toolbar 高度由列表 padding 补偿（body 顶部只让出
//    状态栏，列表能真正滚到玻璃后面）；
// 3. 定位条三钮 / 回底按钮玻璃化后显隐、命中、回底语义不变。2026-12-12 起
//    这四颗按钮与输入栏同一份磨砂面（AdaptiveGlass minimal + tint）；
//    1.4.0 起四颗小按钮改走 liveBlur=false（无 BackdropFilter，保留 tint/rim）；
// 4. 毛玻璃总开关关闭时回退实色（AppBar 仍有一块底色，不是透明洞）。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart' show AdaptiveGlass;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lens_mate/core/api.dart';
import 'package:lens_mate/features/work/work_glass.dart';
import 'package:lens_mate/features/work/work_screen.dart';
import 'package:lens_mate/features/work/work_store.dart';
import 'package:lens_mate/ui/theme_tokens.dart';

void main() {
  final work = WorkStore.instance;

  tearDown(() {
    work.sendSinkForTest = null;
    work.detach();
  });

  // ── pure ──────────────────────────────────────────────────────────────────

  group('workGlassSurfaceAlpha', () {
    Future<LensStore> makeStore([Map<String, Object> seed = const {}]) async {
      SharedPreferences.setMockInitialValues(Map<String, Object>.from(seed));
      return LensStore(await SharedPreferences.getInstance());
    }

    test('深色档用滑条原值；亮色档白 tint 上抬 0.30 并 clamp', () async {
      final store = await makeStore({'lens.workGlassTintAlpha': 0.32});
      expect(workGlassSurfaceAlpha(store, dark: true), 0.32);
      expect(workGlassSurfaceAlpha(store, dark: false), closeTo(0.62, 1e-9));
    });

    test('默认 0.14：深色 0.14 / 亮色 0.44；上下限 clamp', () async {
      final def = await makeStore();
      expect(workGlassSurfaceAlpha(def, dark: true), 0.14);
      expect(workGlassSurfaceAlpha(def, dark: false), closeTo(0.44, 1e-9));
      final high = await makeStore({'lens.workGlassTintAlpha': 0.90});
      expect(workGlassSurfaceAlpha(high, dark: true), 0.90);
      expect(workGlassSurfaceAlpha(high, dark: false), 0.70);
      final low = await makeStore({'lens.workGlassTintAlpha': -1.0});
      expect(workGlassSurfaceAlpha(low, dark: true), -1.0);
      expect(workGlassSurfaceAlpha(low, dark: false), 0.32);
    });

    test('workGlassSettings 跟随亮度：深色黑 tint / 亮色白 tint', () async {
      final store = await makeStore({'lens.workGlassTintAlpha': 0.14});
      final darkSettings = workGlassSettings(store, dark: true);
      expect(darkSettings.glassColor.a, closeTo(0.14, 0.01));
      expect(darkSettings.glassColor.r, lessThan(0.2),
          reason: '深色档黑 tint');
      final lightSettings = workGlassSettings(store, dark: false);
      expect(lightSettings.glassColor.a, closeTo(0.44, 0.01));
      expect(lightSettings.glassColor.r, greaterThan(0.9),
          reason: '亮色档白 tint');
    });
  });

  // ── widget 基建（同 work_rail_v2 / work_bottom_glow 的 pump 方式）────────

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

  void ingest(int seq, String type, Map<String, dynamic> data) => work
      .debugIngestEventForTest({
        'type': type,
        'seq': seq,
        'time': 1700000000000 + seq,
        'data': data,
      });

  /// 6 轮长内容：撑出可滚动距离（定位条 _railCanScroll / 回底按钮都需要）。
  void injectRounds() {
    for (var i = 0; i < 6; i++) {
      work.debugIngestEventForTest(
        userEvent(i * 4, '第$i轮用户提问 ' * 12, 'r$i'),
      );
      ingest(i * 4 + 1, 'turn/start', {'turn': i + 1});
      ingest(i * 4 + 2, 'assistant/message', {
        'message': {
          'content': [
            {'type': 'text', 'text': '第$i轮回复正文 ' * 20}
          ]
        },
        'turn': i + 1,
      });
      ingest(i * 4 + 3, 'turn/end', {
        'turn': i + 1,
        'reason': {'kind': 'completed'}
      });
    }
  }

  Future<LensStore> pumpChat(
    WidgetTester tester, {
    Map<String, Object> prefs = const {},
    FakeViewPadding? viewPadding,
  }) async {
    if (viewPadding != null) {
      // FakeViewPadding 是物理像素：固定 DPR=1，让 24 就是 24 逻辑像素。
      tester.view.devicePixelRatio = 1.0;
      tester.view.padding = viewPadding;
      addTearDown(tester.view.reset);
    }
    SharedPreferences.setMockInitialValues(Map<String, Object>.from(prefs));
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

  State chatState(WidgetTester tester) => tester.state<State>(
        find.byWidgetPredicate(
          (w) => w.runtimeType.toString() == '_ChatView',
        ),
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

  const appBarGlassKey = ValueKey('work-appbar-glass');
  const railGlassKey = ValueKey('work-rail-glass');
  const scrollBottomGlassKey = ValueKey('work-scroll-bottom-glass');

  // ── AppBar ────────────────────────────────────────────────────────────────

  testWidgets('AppBar 透明 + flexibleSpace 玻璃壳，按钮与逻辑原样保留', (tester) async {
    await pumpChat(tester);

    expect(find.byKey(appBarGlassKey), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(appBarGlassKey),
        matching: find.byType(AdaptiveGlass),
      ),
      findsOneWidget,
      reason: '毛玻璃开启时顶栏必须是一块真实玻璃面',
    );

    final appBar = tester.widget<AppBar>(find.byType(AppBar));
    expect(appBar.backgroundColor, Colors.transparent);
    expect(appBar.surfaceTintColor, Colors.transparent);
    expect(appBar.elevation, 0);
    expect(appBar.scrolledUnderElevation, 0);
    expect(appBar.flexibleSpace, isNotNull);
    expect(appBar.leading, isNotNull, reason: '返回按钮逻辑不变');
    expect(appBar.actions, hasLength(3), reason: '设备/设置/文件三钮不变');

    // 玻璃在 flexibleSpace = toolbar 内容下层：点返回仍能离开会话。
    await tester.tap(find.byIcon(Icons.arrow_back));
    await tester.pump();
    expect(find.byIcon(Icons.arrow_back), findsNothing,
        reason: 'flexibleSpace 玻璃不得吞掉 leading 的点击');
  });

  testWidgets('列表 padding 补偿 toolbar，body 顶部只让状态栏', (tester) async {
    // 模拟真机状态栏：AppBar 总高 = 24 + 56 = 80。
    await pumpChat(tester, viewPadding: const FakeViewPadding(top: 24));
    // 空会话走「暂无消息」分支，没有 ListView；先喂两条内容。
    injectRounds();
    await tester.pumpAndSettle();

    final appBarRect = tester.getRect(find.byType(AppBar));
    final listRect = tester.getRect(find.byType(ListView));
    expect(appBarRect.height, 24 + kToolbarHeight);
    expect(listRect.top, 24,
        reason: 'body 顶部只保留状态栏；列表视口延伸到玻璃顶栏后面');
    expect(listRect.top, lessThan(appBarRect.bottom),
        reason: '列表确实从 AppBar 下方开始（否则玻璃没有内容可折射）');

    final pad =
        tester.widget<ListView>(find.byType(ListView)).padding! as EdgeInsets;
    expect(pad.top, 8 + kToolbarHeight,
        reason: '顶栏高度由 padding.top 补偿');
    expect(pad.left, 10);
    expect(pad.right, 10);
    expect(listRect.top + pad.top, appBarRect.bottom + 8,
        reason: '最旧一条消息能停在玻璃顶栏下方 8dp，不被永久遮住');
  });

  // ── 定位条 / 回底按钮 ──────────────────────────────────────────────────────

  testWidgets('定位条三钮玻璃化：显隐不变、仍可点、尺寸不变', (tester) async {
    await pumpChat(tester);
    injectRounds();
    await tester.pumpAndSettle();

    // 2026-12-12:三钮改为常驻挂载（只切 opacity），滚动首帧不再新建
    // 三个 BackdropFilter。平时隐藏 = opacity 0。
    expect(find.byKey(railGlassKey), findsNWidgets(3),
        reason: '三钮常驻挂载（隐藏时 opacity 0，不绘制子树）');
    expect(
      tester
          .widget<Opacity>(
            find
                .ancestor(
                  of: find.byKey(railGlassKey).first,
                  matching: find.byType(Opacity),
                )
                .first,
          )
          .opacity,
      0,
      reason: '平时隐藏 = opacity 0',
    );

    // 上滑列表 → 用户滚动 → 定位条浮出（原 A1 显隐逻辑）。
    await tester.drag(find.byType(ListView), const Offset(0, 120));
    await tester.pump();
    expect(find.byKey(railGlassKey), findsNWidgets(3),
        reason: '三颗按钮各有一块玻璃壳');
    expect(
      tester
          .widget<Opacity>(
            find
                .ancestor(
                  of: find.byKey(railGlassKey).first,
                  matching: find.byType(Opacity),
                )
                .first,
          )
          .opacity,
      1,
      reason: '滚动浮出 = opacity 1',
    );
    expect(
      find.descendant(
        of: find.byKey(railGlassKey).first,
        matching: find.byType(AdaptiveGlass),
      ),
      findsOneWidget,
      reason: '定位条仍是 AdaptiveGlass 玻璃壳（tint + rim 保留）',
    );
    expect(
      find.descendant(
        of: find.byKey(railGlassKey).first,
        matching: find.byType(BackdropFilter),
      ),
      findsNothing,
      reason: '1.4.0: 36px 小圆钮 liveBlur=false，不得再建 BackdropFilter',
    );

    final column = find.byWidgetPredicate(
      (w) => w.runtimeType.toString() == '_WorkRailColumn',
    );
    expect(tester.getSize(column), const Size(36, 132),
        reason: '命中区仍是 36×36、总高一列 132，玻璃不改变布局');
    expect(
      find.descendant(
        of: column,
        matching: find.byType(BackdropFilter),
      ),
      findsNothing,
      reason: '1.4.0: 三钮均无 backdrop 读取（原 GlassBackdropGroup 一并去掉）',
    );

    // 上一轮：玻璃按钮仍可点（命中不被玻璃层吞掉）。
    final scrollable = listScrollable(tester);
    final px0 = scrollable.position.pixels;
    await tester.tap(find.byIcon(Icons.keyboard_arrow_up));
    await tester.pumpAndSettle();
    expect(
      (chatState(tester) as dynamic).debugRoundIndexForTest(),
      isA<int>(),
    );
    expect(scrollable.position.pixels, isNot(closeTo(px0, 0.5)),
        reason: '点「上一轮」应产生跳转，而不是被玻璃挡住');

    // 停止 2 秒后隐藏（原逻辑）。
    await tester.pump(const Duration(milliseconds: 2200));
    expect(
      tester
          .widget<Opacity>(
            find
                .ancestor(
                  of: find.byKey(railGlassKey).first,
                  matching: find.byType(Opacity),
                )
                .first,
          )
          .opacity,
      0,
      reason: '停止 2 秒后隐藏 = opacity 归零（不卸载，下次滚动免重建）',
    );
  });

  testWidgets('回底按钮玻璃化：显隐不变、点击仍回到底部', (tester) async {
    await pumpChat(tester);
    injectRounds();
    await tester.pumpAndSettle();

    expect(find.byIcon(Icons.arrow_downward), findsNothing,
        reason: '初始贴底 → 不显示回底按钮');

    await tester.drag(find.byType(ListView), const Offset(0, 120));
    await tester.pump();
    expect(find.byKey(scrollBottomGlassKey), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(scrollBottomGlassKey),
        matching: find.byType(AdaptiveGlass),
      ),
      findsOneWidget,
      reason: '回底按钮保留 AdaptiveGlass 玻璃壳（tint + rim）',
    );
    expect(
      find.descendant(
        of: find.byKey(scrollBottomGlassKey),
        matching: find.byType(BackdropFilter),
      ),
      findsNothing,
      reason: '1.4.0: 回底小按钮 liveBlur=false，不再建 BackdropFilter',
    );

    await tester.tap(find.byIcon(Icons.arrow_downward));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.arrow_downward), findsNothing,
        reason: '回底后按钮撤下（原 R2 语义）');
    expect(listScrollable(tester).position.pixels, 0.0,
        reason: '点击玻璃按钮必须真的回到底部');
  });

  // ── 总开关关闭：实色回退 ───────────────────────────────────────────────────

  testWidgets('毛玻璃关闭：AppBar/定位条回退实色，无 AdaptiveGlass、可交互', (tester) async {
    await pumpChat(tester, prefs: {'lens.workGlassDock': false});
    expect(find.byKey(appBarGlassKey), findsOneWidget,
        reason: '回退壳仍在，只是从玻璃换成实色底');
    expect(
      find.descendant(
        of: find.byType(AppBar),
        matching: find.byType(AdaptiveGlass),
      ),
      findsNothing,
      reason: '总开关关闭时顶栏不得再有玻璃面',
    );

    final ctx = tester.element(find.byKey(appBarGlassKey));
    final bubbleBg = PLColors.of(ctx).bubbleBg;
    final deco = tester.widget<DecoratedBox>(
      find
          .descendant(
            of: find.byKey(appBarGlassKey),
            matching: find.byType(DecoratedBox),
          )
          .first,
    );
    expect(
      (deco.decoration as BoxDecoration).color,
      bubbleBg,
      reason: '开关关闭时 AppBar 必须有实色底（不能是透明洞）',
    );

    injectRounds();
    await tester.pumpAndSettle();
    await tester.drag(find.byType(ListView), const Offset(0, 120));
    await tester.pump();
    expect(find.byKey(railGlassKey), findsNWidgets(3));
    expect(
      find.descendant(
        of: find.byWidgetPredicate(
          (w) => w.runtimeType.toString() == '_WorkRailColumn',
        ),
        matching: find.byType(AdaptiveGlass),
      ),
      findsNothing,
      reason: '定位条也回退实色',
    );

    // 实色回退下按钮仍可点。
    final scrollable = listScrollable(tester);
    final px0 = scrollable.position.pixels;
    await tester.tap(find.byIcon(Icons.keyboard_arrow_up));
    await tester.pumpAndSettle();
    expect(scrollable.position.pixels, isNot(closeTo(px0, 0.5)),
        reason: '实色回退按钮的点击路径必须保持原样');
    expect(tester.takeException(), isNull);
  });
}
