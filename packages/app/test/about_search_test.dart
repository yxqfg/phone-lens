import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lens_mate/features/settings/about_screen.dart';

/// Pumps the About & Help page with a themed MaterialApp. PackageInfo throws
/// in tests (no platform plugin); the screen already catches that, so the
/// version line just stays in its fallback form.
Future<void> pumpAboutScreen(WidgetTester tester) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF3B7CB5)),
        useMaterial3: true,
      ),
      home: const AboutScreen(),
    ),
  );
  await tester.pumpAndSettle();
}

Finder helpSearchField() => find.byType(TextField);

void main() {
  testWidgets('searching filters to matched entries only', (tester) async {
    await pumpAboutScreen(tester);

    await tester.enterText(helpSearchField(), '配对');
    await tester.pumpAndSettle();

    // Matched entries stay visible (title hit + body hit).
    expect(find.text('2. 配对'), findsOneWidget);
    expect(find.text('配对失败'), findsOneWidget);
    expect(find.text('版本一致性'), findsOneWidget); // body contains 连接与配对
    expect(find.text('多设备'), findsOneWidget); // body contains 配对

    // Non-matching entries disappear, body text included.
    expect(find.text('闪光灯'), findsNothing);
    expect(find.textContaining('取景页右上角闪光灯按钮'), findsNothing);

    // Grouping is preserved for groups that still have hits.
    expect(find.text('快速上手'), findsOneWidget);
    expect(find.text('常用设置'), findsOneWidget);
    expect(find.text('连接与异常处理'), findsOneWidget);
  });

  testWidgets('search with no hit shows the empty state', (tester) async {
    await pumpAboutScreen(tester);

    await tester.enterText(helpSearchField(), 'zzzz');
    await tester.pumpAndSettle();

    expect(find.text('未找到相关内容'), findsOneWidget);
    expect(find.text('换个关键词试试'), findsOneWidget);
    expect(find.text('2. 配对'), findsNothing);

    // Contacts are not part of the search and stay visible.
    expect(find.text('联系'), findsOneWidget);
    expect(find.text('云下千风过'), findsOneWidget);
  });

  testWidgets('clearing the search restores the full content', (tester) async {
    await pumpAboutScreen(tester);

    await tester.enterText(helpSearchField(), '配对');
    await tester.pumpAndSettle();
    expect(find.text('闪光灯'), findsNothing);

    // The trailing clear button wipes query and results filter.
    expect(find.byIcon(Icons.clear), findsOneWidget);
    await tester.tap(find.byIcon(Icons.clear));
    await tester.pumpAndSettle();

    expect(find.text('闪光灯'), findsOneWidget);
    expect(find.text('1. 电脑端'), findsOneWidget);
    expect(find.text('批量上传'), findsOneWidget);
    expect(find.byIcon(Icons.clear), findsNothing);
  });

  testWidgets('search field and section chips are present', (tester) async {
    await pumpAboutScreen(tester);

    expect(helpSearchField(), findsOneWidget);
    final field = tester.widget<TextField>(helpSearchField());
    expect(field.decoration?.hintText, '搜索帮助内容');
    expect(field.decoration?.prefixIcon, isA<Icon>());
    expect((field.decoration!.prefixIcon! as Icon).icon, Icons.search);

    expect(find.byType(ActionChip), findsNWidgets(4));
    expect(find.widgetWithText(ActionChip, '快速上手'), findsOneWidget);
    expect(find.widgetWithText(ActionChip, '常用设置'), findsOneWidget);
    expect(find.widgetWithText(ActionChip, '工作 (Beta)'), findsOneWidget);
    expect(find.widgetWithText(ActionChip, '连接与异常处理'), findsOneWidget);

    // Chips step aside while searching so they don't compete with results.
    await tester.enterText(helpSearchField(), '配对');
    await tester.pumpAndSettle();
    expect(find.byType(ActionChip), findsNothing);
  });

  testWidgets('work help entries are searchable', (tester) async {
    await pumpAboutScreen(tester);

    // 1.2.0 新增的工作章节必须可被搜到(用户反馈此前帮助页缺工作内容)。
    // 注意用正文片段断言:find.text 会连搜索框里的输入文本一起命中。
    await tester.enterText(helpSearchField(), '定位条');
    await tester.pumpAndSettle();
    expect(find.text('工作 (Beta)'), findsOneWidget); // group heading kept
    expect(find.textContaining('贴边定位条'), findsOneWidget);
    expect(find.text('闪光灯'), findsNothing);

    await tester.enterText(helpSearchField(), '权限档位');
    await tester.pumpAndSettle();
    expect(find.textContaining('以电脑端实际提供的档位为准'), findsOneWidget);
    expect(find.textContaining('贴边定位条'), findsNothing);
  });

  testWidgets('tapping a section chip scrolls to its group heading', (tester) async {
    await pumpAboutScreen(tester);

    // The chip label sits in the scroll content too, so the last match in
    // tree order is the group heading rendered further down the Column.
    final heading = find
        .descendant(
          of: find.byType(SingleChildScrollView),
          matching: find.text('连接与异常处理'),
        )
        .last;
    final before = tester.getTopLeft(heading).dy;

    final scrollable = tester.state<ScrollableState>(
      find.descendant(
        of: find.byType(SingleChildScrollView),
        matching: find.byType(Scrollable),
      ),
    );
    final beforeOffset = scrollable.position.pixels;

    await tester.tap(find.widgetWithText(ActionChip, '连接与异常处理'));
    await tester.pumpAndSettle();

    final after = tester.getTopLeft(heading).dy;
    expect(scrollable.position.pixels, greaterThan(beforeOffset));
    expect(after, lessThan(before));
    expect(after, lessThan(300)); // near the top of the scroll viewport
  });
}
