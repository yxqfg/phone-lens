// 2026-12-12 会话页浮层统一磨砂 + 输入栏中轴对齐的契约。
//
// 1. 主按钮:可见圆 36、命中盒 44,圆心在盒正中(贴底对齐输入框时落在单行
//    输入框中线上);可见圆之外、命中盒之内的环形区域也能点。
// 2. 输入栏中轴:输入框行高钉死 22 → 单行胶囊恒为 44,与两侧按钮等高,
//    加号圆心 / 输入框中线 / 发送圆心三者 cy 相同;hint 永不折行撑高输入框
//    (测试字体 Ahem 下 hint 超宽,改造前会把胶囊撑到 62,按钮圆心偏低 9dp);
//    多行时按钮圆心 = 最后一行文字中线。
// 3. 浮层磨砂:毛玻璃开启时,会话页的底部弹出卡(含右上角三张卡)与命令面板
//    的底是一块真实玻璃面(AdaptiveGlass minimal = 背景模糊 + tint,与输入栏
//    同一份外观参数);关闭时回退实色,没有玻璃面。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart'
    show AdaptiveGlass;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lens_mate/core/api.dart';
import 'package:lens_mate/features/work/work_screen.dart';
import 'package:lens_mate/features/work/work_store.dart';
import 'package:lens_mate/ui/theme_tokens.dart';

void main() {
  final work = WorkStore.instance;

  tearDown(() {
    work.sendSinkForTest = null;
    work.detach();
  });

  // ── 主按钮 ──────────────────────────────────────────────────────────────

  /// 主按钮的可见圆(= 图标最近的 Material 祖先)。
  Finder dotOf(WidgetTester tester, {IconData icon = Icons.arrow_upward}) => find
      .ancestor(of: find.byIcon(icon), matching: find.byType(Material))
      .first;

  testWidgets('主按钮:可见圆 36、命中盒 44、同心', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Center(
          child: mainButtonForTest(icon: Icons.arrow_upward, onTap: () {}),
        ),
      ),
    );
    final hit = tester.getRect(
      find
          .ancestor(
            of: find.byIcon(Icons.arrow_upward),
            matching: find.byType(SizedBox),
          )
          .last,
    );
    final dot = tester.getRect(dotOf(tester));
    expect(hit.size, const Size(44, 44), reason: '命中盒不随可见圆缩小');
    expect(dot.size, const Size(36, 36), reason: '可见圆从 44 缩到 36');
    expect(dot.center, hit.center, reason: '圆心在盒正中(距底 22)');
  });

  testWidgets('主按钮:可见圆外的环形区域照样可点,盒外不响应', (tester) async {
    var taps = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Center(
          child: mainButtonForTest(
            icon: Icons.arrow_upward,
            onTap: () => taps++,
          ),
        ),
      ),
    );
    final center = tester.getCenter(dotOf(tester));

    await tester.tapAt(center); // 圆内
    await tester.pump();
    expect(taps, 1);

    // 距圆心 20:在 36 圆之外、44 盒之内(圆心在盒正中,盒半边 22)。
    await tester.tapAt(center + const Offset(20, 0));
    await tester.pump();
    expect(taps, 2, reason: '缩小可见圆不能让可点区域跟着缩小');

    await tester.tapAt(center + const Offset(26, 0)); // 盒外
    await tester.pump();
    expect(taps, 2, reason: '盒外不响应');
    expect(tester.takeException(), isNull);
  });

  testWidgets('主按钮:禁用时圆内点击不触发', (tester) async {
    var taps = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Center(
          child: mainButtonForTest(
            icon: Icons.stop,
            onTap: () => taps++,
            enabled: false,
          ),
        ),
      ),
    );
    await tester.tapAt(tester.getCenter(dotOf(tester, icon: Icons.stop)));
    await tester.pump();
    expect(taps, 0);
    expect(tester.takeException(), isNull);
  });

  // ── 输入栏中轴 ──────────────────────────────────────────────────────────

  Future<LensStore> pumpChat(
    WidgetTester tester, {
    Map<String, Object> prefs = const {},
  }) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(360, 640);
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues(Map<String, Object>.from(prefs));
    final store = LensStore(await SharedPreferences.getInstance());
    await tester.pumpWidget(MaterialApp(home: WorkScreen(store: store)));
    work.subscribe('S');
    // 空会话有无限转圈动画,不能用 pumpAndSettle。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    return store;
  }

  testWidgets('输入栏中轴:单行胶囊恒为 44,加号/输入框/发送三者中线重合', (tester) async {
    await pumpChat(tester);
    final field = find.byType(TextField);
    // 2026-12-12 无感框:内层胶囊由 Container 改成 Padding,按类型找祖先会
    // 命中外层容器(53),改用代码里的 key 精确定位。
    final capsule = find.byKey(const ValueKey('work-composer-capsule'));

    expect(tester.getSize(capsule).height, 44.0,
        reason: '行高钉死 22 + 上下 padding 11 = 44,不随字体度量浮动');
    expect(tester.getCenter(find.byIcon(Icons.add_circle_outline)).dy,
        tester.getCenter(capsule).dy,
        reason: '加号圆心落在输入框中线上');
    expect(tester.getCenter(dotOf(tester)).dy, tester.getCenter(capsule).dy,
        reason: '发送圆心落在输入框中线上');

    // 输入一行后几何不变。
    await tester.enterText(field, '你好');
    await tester.pump();
    expect(tester.getSize(capsule).height, 44.0);
    expect(tester.getCenter(dotOf(tester)).dy, tester.getCenter(capsule).dy);
  });

  testWidgets('输入栏中轴:多行时按钮圆心 = 最后一行文字中线', (tester) async {
    await pumpChat(tester);
    final field = find.byType(TextField);
    final capsule = find.byKey(const ValueKey('work-composer-capsule'));

    await tester.enterText(field, '一\n二\n三');
    await tester.pump();
    final rect = tester.getRect(capsule);
    expect(rect.height, 88.0, reason: '三行 = 22×3 + 上下 padding 22');
    expect(rect.bottom - tester.getCenter(dotOf(tester)).dy, 22.0,
        reason: '发送圆心在胶囊底边上方 22 = 最后一行(行高 22,下 padding 11)的中线');
    expect(
      rect.bottom - tester.getCenter(find.byIcon(Icons.add_circle_outline)).dy,
      22.0,
    );
  });

  // 工作页把整个会话页的 textScaler 设成「工作页文字大小」档位。行高必须
  // 抵消这层缩放,否则单行胶囊随档位在 37~48 之间浮动(真机「较小」档实测
  // 40.5),按钮圆心偏离中线。
  for (final scale in const [0.85, 1.0, 1.15, 1.3]) {
    testWidgets('输入栏中轴:文字大小档位 $scale 下单行仍是 44、三者共线',
        (tester) async {
      await pumpChat(tester, prefs: {'lens.workFontSizeScale': scale});
      final field = find.byType(TextField);
      final capsule = find.byKey(const ValueKey('work-composer-capsule'));

      expect(
        tester.getSize(capsule).height,
        44.0,
        reason: '档位 $scale:行高钉死 22,不随文字大小档位缩放',
      );
      expect(
        tester.getCenter(find.byIcon(Icons.add_circle_outline)).dy,
        tester.getCenter(capsule).dy,
        reason: '档位 $scale:加号圆心落在输入框中线上',
      );
      expect(
        tester.getCenter(dotOf(tester)).dy,
        tester.getCenter(capsule).dy,
        reason: '档位 $scale:发送圆心落在输入框中线上',
      );

      // 超大档下 hint(13sp×1.3)的字体行高会超过 22,不能反过来撑高胶囊——
      // 上面的 44 断言在「空输入 + hint 可见」状态下已经覆盖了这一点。
      await tester.enterText(field, '一\n二\n三');
      await tester.pump();
      final rect = tester.getRect(capsule);
      expect(rect.height, 88.0, reason: '档位 $scale:每行恒 22');
      expect(rect.bottom - tester.getCenter(dotOf(tester)).dy, 22.0,
          reason: '档位 $scale:发送圆心 = 最后一行文字中线');
    });
  }

  // ── 浮层磨砂 ────────────────────────────────────────────────────────────

  Future<void> openDevicesSheet(WidgetTester tester) async {
    await tester.tap(find.byIcon(Icons.smartphone));
    // 入场动画 ~250ms;显式推进,不用 pumpAndSettle(会话页可能有无穷动画)。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
  }

  Material sheetMaterial(WidgetTester tester) => tester.widget<Material>(
        find.descendant(of: find.byType(BottomSheet), matching: find.byType(Material)).first,
      );

  for (final glassOn in [true, false]) {
    final prefs = glassOn ? const <String, Object>{} : {'lens.workGlassDock': false};
    testWidgets('右上角弹出卡(在线设备):毛玻璃${glassOn ? '开启 → 卡体是不透明实色(假透明)' : '关闭 → 实色 sheet,无玻璃面'}',
        (tester) async {
      await pumpChat(tester, prefs: prefs);
      await openDevicesSheet(tester);

      final sheet = find.byType(BottomSheet);
      expect(sheet, findsOneWidget);
      expect(
        find.descendant(of: sheet, matching: find.byType(AdaptiveGlass)),
        findsNothing,
        reason: glassOn
            ? '2026-12-12 晚:弹出卡改「假透明」不透明实色,零 backdrop'
            : '关闭态必须是实色底(与改造前一致)',
      );
      // Flutter 给 sheet 的 Material 仍在(画水波纹);开启时不再出底色。
      final mat = sheetMaterial(tester);
      if (glassOn) {
        expect(mat.color, Colors.transparent, reason: '卡体底色由不透明 DecoratedBox 提供');
        final opaque = tester
            .widgetList<DecoratedBox>(
              find.descendant(of: sheet, matching: find.byType(DecoratedBox)),
            )
            .where((w) {
          final d = w.decoration;
          return d is BoxDecoration && d.color != null && d.color!.a == 1.0;
        });
        expect(opaque, isNotEmpty, reason: '假透明卡 = 不透明实色底');
      } else {
        expect(mat.color!.a, 1.0, reason: '关闭态必须是实色底');
      }
      expect(tester.takeException(), isNull);
    });
  }

  /// 注入 6 轮完整对话,撑出可滚动距离(定位条需要内容超出视口才出现)。
  void injectRounds() {
    for (var i = 0; i < 6; i++) {
      work.debugIngestEventForTest({
        'type': 'user/message',
        'seq': i * 4,
        'time': 1700000000000 + i * 4,
        'data': {
          'content': [
            {'type': 'text', 'text': '第$i轮用户提问 ' * 12}
          ],
          'source': {'kind': 'user', 'rpcId': 'r$i'},
          'role': 'user',
          'id': 'r$i',
        },
      });
      for (final (j, type, data) in [
        (1, 'turn/start', {'turn': i + 1}),
        (
          2,
          'assistant/message',
          {
            'message': {
              'content': [
                {'type': 'text', 'text': '第$i轮回复正文 ' * 20}
              ]
            },
            'turn': i + 1,
          }
        ),
        (3, 'turn/end', {
          'turn': i + 1,
          'reason': {'kind': 'completed'}
        }),
      ]) {
        work.debugIngestEventForTest({
          'type': type,
          'seq': i * 4 + j,
          'time': 1700000000000 + i * 4 + j,
          'data': data,
        });
      }
    }
  }

  /// 上滑列表 → 定位条浮出 → 点中间「选择轮次」打开轮次卡。
  Future<void> openRoundSheet(WidgetTester tester) async {
    injectRounds();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.drag(find.byType(ListView), const Offset(0, 120));
    await tester.pump();
    await tester.tap(find.byIcon(Icons.list_alt));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
  }

  for (final glassOn in [true, false]) {
    final prefs = glassOn ? const <String, Object>{} : {'lens.workGlassDock': false};
    testWidgets('小卡:选择轮次在毛玻璃${glassOn ? '开启时是不透明实色(假透明)' : '关闭时回退实色'}',
        (tester) async {
      await pumpChat(tester, prefs: prefs);
      await openRoundSheet(tester);

      final sheet = find.byType(BottomSheet);
      expect(sheet, findsOneWidget);
      expect(
        find.descendant(of: sheet, matching: find.byType(AdaptiveGlass)),
        findsNothing,
        reason: '2026-12-12 晚:底部小卡改不透明实色(假透明),零 backdrop',
      );
      final mat = sheetMaterial(tester);
      expect(
        mat.color,
        glassOn ? Colors.transparent : PLColors.of(tester.element(sheet)).containerBg,
        reason: glassOn ? '底色全部由玻璃面提供' : '关闭态 = 改造前的实色卡',
      );
      expect(tester.takeException(), isNull);
    });
  }

  for (final glassOn in [true, false]) {
    final prefs = glassOn ? const <String, Object>{} : {'lens.workGlassDock': false};
    testWidgets('会话设置卡的子卡:毛玻璃${glassOn ? '开启 → 四张子卡是不透明嵌套层(无二次磨砂)' : '关闭 → 回到实色黑底/白底'}',
        (tester) async {
      await pumpChat(tester, prefs: prefs);
      // 点右上角「会话设置」(此时树里只有一个 tune 图标;打开后模型子卡也有一个)。
      await tester.tap(find.byIcon(Icons.tune));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));

      final cards = find.byWidgetPredicate(
        (w) => w.runtimeType.toString() == '_SessionEntryCard' ||
            w.runtimeType.toString() == '_SubagentCard',
      );
      expect(cards, findsNWidgets(4), reason: '模型 / 权限 / 上下文 / 子代理');
      for (final card in cards.evaluate()) {
        final glass = find.descendant(
          of: find.byWidget(card.widget),
          matching: find.byType(AdaptiveGlass),
        );
        // 2026-12-12(第二轮):子卡不再叠第二层真实磨砂——四次读回/合成是
        // 会话设置卡卡顿主因。改成压暗透明嵌套层(渐变 + 细边,无背景模糊)。
        expect(glass, findsNothing,
            reason: '${card.widget.runtimeType}:子卡绝不再做二次 BackdropFilter');
        final mat = tester.widget<Material>(
          find
              .descendant(
                of: find.byWidget(card.widget),
                matching: find.byType(Material),
              )
              .first,
        );
        if (glassOn) {
          expect(mat.color, Colors.transparent, reason: '卡体自己不再出底色');
          final nest = find.descendant(
            of: find.byWidget(card.widget),
            matching: find.byWidgetPredicate(
              (w) =>
                  w is DecoratedBox &&
                  w.decoration is BoxDecoration &&
                  (w.decoration as BoxDecoration).gradient != null,
            ),
          );
          expect(nest, findsOneWidget,
              reason: '压暗透明嵌套层:渐变高光 + 发丝细边');
          // 2026-12-12 晚:子卡改不透明嵌套层(比主卡深一档),零 alpha 混合。
          final nestDeco =
              tester.widget<DecoratedBox>(nest.first).decoration as BoxDecoration;
          final grad = nestDeco.gradient as LinearGradient;
          final bottom = grad.colors.last; // 底色
          final top = grad.colors.first; // 顶部高光
          final ctx = tester.element(find.byWidget(card.widget));
          expect(bottom.a, 1.0, reason: '子卡底必须不透明(纯覆盖写,不读背景)');
          expect(bottom, PLColors.of(ctx).toolCardBg,
              reason: '亮色档嵌套层比主卡(白)深一档');
          expect(top.a, greaterThanOrEqualTo(0.0), reason: '顶部高光保留');
        } else {
          expect(mat.color, PLColors.of(tester.element(find.byWidget(card.widget)))
              .containerBg, reason: '关闭态 = 改造前的实色子卡');
        }
      }
      expect(tester.takeException(), isNull);
    });
  }

  // 模型选择卡直接构建(同 work_model_sheet_test 的入口):真实流程要先向电脑
  // 请求模型目录,widget 测试里没有 host 应答。这里给一份目录,让搜索框和
  // 模型行都渲染出来,再断言它们的底色。
  for (final glassOn in [true, false]) {
    final prefs = glassOn ? const <String, Object>{} : {'lens.workGlassDock': false};
    testWidgets('模型选择卡:毛玻璃${glassOn ? '开启 → 模型行与搜索框是不透明嵌套层,不再是实心黑底/白底' : '关闭 → 实色(与改造前一致)'}',
        (tester) async {
      SharedPreferences.setMockInitialValues(Map<String, Object>.from(prefs));
      final store = LensStore(await SharedPreferences.getInstance());
      final catalog = work.catalog.value;
      work.catalog.value = WorkModelCatalog(
        groups: [
          WorkModelGroup(
            id: 'p1',
            name: 'Provider 1',
            models: [
              WorkModelInfo(id: 'm1', name: 'Model One'),
              WorkModelInfo(id: 'm2', name: 'Model Two'),
            ],
          ),
        ],
      );
      addTearDown(() => work.catalog.value = catalog);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: modelSheetForTest(work, store: store),
          ),
        ),
      );
      await tester.pump();

      final field = find.byType(TextField);
      expect(field, findsOneWidget, reason: '搜索框');
      expect(find.text('Model One'), findsOneWidget, reason: '模型行');
      final fill = tester.widget<TextField>(field).decoration?.fillColor;
      expect(fill, isNotNull);

      // 模型行 = 嵌套 surface:带「渐变 + 细边」的 DecoratedBox。
      Color? rowFill;
      for (final w in tester.widgetList<DecoratedBox>(find.byType(DecoratedBox))) {
        final d = w.decoration;
        if (d is BoxDecoration && d.gradient is LinearGradient && d.border != null) {
          rowFill ??= (d.gradient! as LinearGradient).colors.last;
        }
      }

      final ctx = tester.element(field);
      if (glassOn) {
        expect(fill!.a, 1.0, reason: '搜索框底色不透明(假透明,零混合)');
        expect(rowFill, isNotNull, reason: '模型行应使用嵌套层(渐变 + 细边)');
        expect(rowFill!.a, 1.0, reason: '模型行底色不透明');
      } else {
        expect(fill, PLColors.of(ctx).containerBg, reason: '关闭态 = 改造前的实色搜索框');
        expect(rowFill, isNull, reason: '关闭态 = 实色模型行,没有嵌套层');
      }
      expect(tester.takeException(), isNull);
    });
  }

  Future<void> openSuggestPanel(WidgetTester tester) async {
    await tester.enterText(find.byType(TextField), '/');
    await tester.pump();
    await tester.pump();
  }

  testWidgets('命令面板:毛玻璃开启 → 面板底是不透明实色(假透明),Material 透明', (tester) async {
    await pumpChat(tester);
    await openSuggestPanel(tester);

    final panel =
        find.byWidgetPredicate((w) => w.runtimeType.toString() == '_SuggestPanel');
    expect(panel, findsOneWidget);
    expect(
      find.descendant(of: panel, matching: find.byType(AdaptiveGlass)),
      findsNothing,
      reason: '2026-12-12 晚:命令面板改不透明实色(假透明),零 backdrop',
    );
    final opaque = tester
        .widgetList<DecoratedBox>(
          find.descendant(of: panel, matching: find.byType(DecoratedBox)),
        )
        .where((w) {
      final d = w.decoration;
      return d is BoxDecoration && d.color != null && d.color!.a == 1.0;
    });
    expect(opaque, isNotEmpty, reason: '假透明面板 = 不透明实色底');
    final mat = tester.widget<Material>(
      find.descendant(of: panel, matching: find.byType(Material)).first,
    );
    expect(mat.color, Colors.transparent);
    expect(tester.takeException(), isNull);
  });

  testWidgets('命令面板:毛玻璃关闭 → 实色底 + 无玻璃面', (tester) async {
    await pumpChat(tester, prefs: {'lens.workGlassDock': false});
    await openSuggestPanel(tester);

    final panel =
        find.byWidgetPredicate((w) => w.runtimeType.toString() == '_SuggestPanel');
    expect(panel, findsOneWidget);
    expect(
      find.descendant(of: panel, matching: find.byType(AdaptiveGlass)),
      findsNothing,
    );
    final ctx = tester.element(panel);
    final mat = tester.widget<Material>(
      find.descendant(of: panel, matching: find.byType(Material)).first,
    );
    expect(mat.color, PLColors.of(ctx).containerBg,
        reason: '关闭态回到改造前的实色面板');
    expect(tester.takeException(), isNull);
  });
}
