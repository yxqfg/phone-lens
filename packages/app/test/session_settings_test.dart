import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lens_mate/core/api.dart' show LensStore;
import 'package:lens_mate/features/settings/settings_subpages.dart';
import 'package:lens_mate/features/work/work_presets.dart';

void main() {
  Future<LensStore> makeStore({Map<String, Object> seed = const {}}) async {
    SharedPreferences.setMockInitialValues(Map<String, Object>.from(seed));
    return LensStore(await SharedPreferences.getInstance());
  }

  Finder defaultModeTile() => find.widgetWithText(ListTile, '默认模式');

  testWidgets('默认手动选择时默认模式不可调整，切换直达后可选', (tester) async {
    final store = await makeStore();
    var changed = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: NewSessionSettingsPage(store: store, onChanged: () => changed++),
      ),
    );

    expect(find.text('使用默认模式'), findsOneWidget);
    expect(find.text('每次选择模式'), findsOneWidget);
    expect(defaultModeTile(), findsOneWidget);
    expect(tester.widget<ListTile>(defaultModeTile()).enabled, isFalse);
    expect(find.text('先切换为「使用默认模式」后再调整'), findsOneWidget);
    await tester.tap(defaultModeTile());
    await tester.pumpAndSettle();
    expect(find.text('选择模式'), findsNothing);

    await tester.tap(find.text('使用默认模式'));
    await tester.pumpAndSettle();
    expect(store.workNewSessionMode, LensStore.workNewSessionDirect);
    expect(store.workDefaultPreset, LensStore.workPresetStandard);
    expect(changed, 1);
    expect(tester.widget<ListTile>(defaultModeTile()).enabled, isTrue);
    expect(find.text(workPresetModes.first.description), findsOneWidget);
  });

  testWidgets('默认模式弹层高亮当前值，取消不写入，选择后落盘', (tester) async {
    final store = await makeStore(
      seed: {
        'lens.workNewSessionMode': 'direct',
        'lens.workDefaultPreset': 'ptc',
      },
    );
    var changed = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: NewSessionSettingsPage(store: store, onChanged: () => changed++),
      ),
    );

    expect(find.text('PTC模式'), findsOneWidget, reason: '副标题显示当前默认模式');
    await tester.tap(defaultModeTile());
    await tester.pumpAndSettle();
    expect(find.text('选择模式'), findsOneWidget);
    expect(
      find.byIcon(Icons.check_circle),
      findsOneWidget,
      reason: 'initialPreset 高亮当前默认模式',
    );
    final highlighted = tester.widget<Text>(
      find.descendant(
        of: find
            .ancestor(
              of: find.byIcon(Icons.check_circle),
              matching: find.byType(InkWell),
            )
            .first,
        matching: find.text('PTC模式'),
      ),
    );
    expect(highlighted.style?.color, isNot(Colors.grey));

    await tester.tapAt(const Offset(8, 8));
    await tester.pumpAndSettle();
    expect(store.workDefaultPreset, LensStore.workPresetPtc);
    expect(changed, 0);

    await tester.tap(defaultModeTile());
    await tester.pumpAndSettle();
    await tester.tap(find.text('创造模式'));
    await tester.pumpAndSettle();
    expect(store.workDefaultPreset, LensStore.workPresetCordis);
    expect(changed, 1);
    expect(find.text('创造模式'), findsOneWidget);
  });

  testWidgets('工作设置入口显示摘要，子页返回后刷新', (tester) async {
    final store = await makeStore();
    var changed = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: WorkBetaSettingsPage(store: store, onChanged: () => changed++),
      ),
    );

    final entry = find.widgetWithText(ListTile, '新建会话');
    expect(entry, findsOneWidget);
    expect(find.text('每次选择模式'), findsOneWidget);
    expect(find.text('默认模式'), findsNothing, reason: '默认模式已收进子页');

    await tester.tap(find.text('新建会话'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('使用默认模式'));
    await tester.pumpAndSettle();
    await tester.pageBack();
    await tester.pumpAndSettle();

    expect(find.text('直接开始 · 标准模式'), findsOneWidget);
    expect(changed, 1);
  });
}
