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

Finder helpContentText(String text) => find.descendant(
  of: find.byType(SingleChildScrollView),
  matching: find.text(text),
);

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
    expect(find.textContaining('工具钮展开后的闪光灯'), findsNothing);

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
    expect(find.widgetWithText(ActionChip, '工作'), findsOneWidget);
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
    expect(find.text('工作'), findsOneWidget); // group heading kept
    expect(find.textContaining('贴边定位条'), findsOneWidget);
    expect(find.text('闪光灯'), findsNothing);

    await tester.enterText(helpSearchField(), '权限档位');
    await tester.pumpAndSettle();
    expect(find.textContaining('以电脑端实际提供的档位为准'), findsOneWidget);
    expect(find.textContaining('贴边定位条'), findsNothing);
  });

  testWidgets('1.3.7 help entries are searchable', (tester) async {
    await pumpAboutScreen(tester);

    // 顶部副标题覆盖拍照与录像。
    expect(find.text('手机拍照/录像 → dsh 会话 · 实时取景'), findsOneWidget);

    // 取景页工具钮(收纳上传画质/闪光灯/前后置)与画质快捷。
    await tester.enterText(helpSearchField(), '工具钮');
    await tester.pumpAndSettle();
    expect(find.text('取景页工具钮与画质快捷'), findsOneWidget);
    expect(find.textContaining('点工具钮向左展开'), findsOneWidget);
    expect(find.text('闪光灯'), findsOneWidget); // 文案已改为工具钮展开后的闪光灯
    expect(find.textContaining('工具钮展开后的闪光灯'), findsOneWidget);

    // 视频录制与视频画质。
    await tester.enterText(helpSearchField(), '录像');
    await tester.pumpAndSettle();
    expect(find.text('视频录制'), findsOneWidget);
    expect(find.textContaining('继续按住 1.5 秒开始录像'), findsOneWidget);
    expect(find.textContaining('点击快门停止'), findsOneWidget);
    expect(find.textContaining('最长 60 秒自动停止'), findsOneWidget);

    await tester.enterText(helpSearchField(), '视频画质');
    await tester.pumpAndSettle();
    expect(find.text('视频录制'), findsOneWidget);
    expect(find.textContaining('360P / 720P / 1080P'), findsOneWidget);

    // 发送历史已改为 图片/视频留档。
    await tester.enterText(helpSearchField(), '视频留档');
    await tester.pumpAndSettle();
    expect(find.text('发送历史'), findsOneWidget);
    expect(find.textContaining('仅记录/图片/视频留档/不留痕迹'), findsOneWidget);
    expect(find.textContaining('仅记录/图片留档'), findsNothing);

    // 长按会话改名。
    await tester.enterText(helpSearchField(), '会话改名');
    await tester.pumpAndSettle();
    expect(find.text('长按会话改名'), findsOneWidget);
    expect(find.textContaining('长按任一会话 → 改名'), findsOneWidget);
    expect(find.textContaining('长按组头改的是工作区名'), findsOneWidget);
    expect(find.text('闪光灯'), findsNothing);

    // 待发送队列 / 暂停。
    await tester.enterText(helpSearchField(), '待发送队列');
    await tester.pumpAndSettle();
    expect(helpContentText('待发送队列'), findsOneWidget);
    expect(find.textContaining('红色暂停'), findsOneWidget);
    expect(find.textContaining('可编辑、删除或立即发送'), findsOneWidget);

    // 远程连接(实验)。
    await tester.enterText(helpSearchField(), '远程');
    await tester.pumpAndSettle();
    expect(find.text('远程连接（实验）'), findsOneWidget);
    expect(find.textContaining('不自动推流预览'), findsOneWidget);
    expect(find.textContaining('10.x.x.x:端口:配对码'), findsWidgets);
    expect(find.textContaining('unrecognized Host'), findsOneWidget);

    // 自动选择可用连接(取景页与工作页断线/重连失败均生效)。
    await tester.enterText(helpSearchField(), '自动选择可用连接');
    await tester.pumpAndSettle();
    expect(helpContentText('自动选择可用连接'), findsOneWidget);
    expect(find.textContaining('断线/重连失败时均生效'), findsOneWidget);
  });

  testWidgets('IPv6, virtual-network and P2P-only help entries are searchable', (
    tester,
  ) async {
    await pumpAboutScreen(tester);

    // IPv6 公网直连:remote.enabled + remote.host "::" 自动生成 http v2 配对码。
    await tester.enterText(helpSearchField(), 'IPv6');
    await tester.pumpAndSettle();
    expect(helpContentText('IPv6 公网直连'), findsOneWidget);
    expect(find.textContaining('remote.host 设为 "::"'), findsOneWidget);
    expect(find.textContaining('双栈监听'), findsOneWidget);
    expect(find.textContaining('仅建议实验/可信网络'), findsOneWidget);
    expect(find.textContaining('光猫/路由器和 Windows 防火墙'), findsOneWidget);

    // 虚拟网配对码(EasyTier 等组网):直接扫这张码,不用手输 IP + 8 位码,也无需远程开关;按局域网处理可推流。
    await tester.enterText(helpSearchField(), '虚拟网');
    await tester.pumpAndSettle();
    expect(helpContentText('虚拟网配对码'), findsOneWidget);
    expect(find.textContaining('终端、Web 面板与 dsh 悬浮窗'), findsOneWidget);
    expect(find.textContaining('不用手输 IP + 8 位配对码'), findsOneWidget);
    expect(find.textContaining('也不需要开启「远程连接(实验)」'), findsOneWidget);
    expect(find.textContaining('按局域网连接处理,可推流预览'), findsOneWidget);
    expect(find.textContaining('et_1'), findsOneWidget);
    expect(find.textContaining('2Mbit/s 等中转带宽'), findsNothing);
    expect(find.text('闪光灯'), findsNothing);

    // 仅 P2P 直连(默认开启):EasyTier/easytier-cli 判断中继,打洞恢复后自动重连。
    await tester.enterText(helpSearchField(), 'P2P');
    await tester.pumpAndSettle();
    expect(helpContentText('仅 P2P 直连'), findsOneWidget);
    expect(find.textContaining('easytier-cli'), findsOneWidget);
    expect(find.textContaining('打洞直连恢复后会自动重连'), findsOneWidget);
    expect(find.textContaining('暂时无法判断是否中转'), findsOneWidget);
    expect(find.textContaining('旧版 host 会忽略该标记'), findsOneWidget);
    expect(find.text('闪光灯'), findsNothing);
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

  testWidgets('1.3.8 help entries are searchable', (tester) async {
    await pumpAboutScreen(tester);

    await tester.enterText(helpSearchField(), '对话内容搜索');
    await tester.pumpAndSettle();
    expect(find.textContaining('电脑端 DSH 会话内容'), findsOneWidget);

    await tester.enterText(helpSearchField(), '次级输出与折叠');
    await tester.pumpAndSettle();
    expect(find.textContaining('展开后按 Markdown/LaTeX 渲染'), findsOneWidget);
  });

  testWidgets('1.4.0 help entries are searchable', (tester) async {
    await pumpAboutScreen(tester);

    // 对话内容搜索 → 定位命中轮次 + 搜索导航条（上一处/下一处/退出）。
    await tester.enterText(helpSearchField(), '搜索导航条');
    await tester.pumpAndSettle();
    expect(find.textContaining('上一处/下一处'), findsOneWidget);
    expect(find.textContaining('折叠组/折叠块内的命中会自动展开'), findsOneWidget);

    // 三个连接开关默认开启（1.4.0）。
    await tester.enterText(helpSearchField(), '自动选择可用连接');
    await tester.pumpAndSettle();
    expect(find.textContaining('默认开启(1.4.0 起)'), findsOneWidget);
    expect(find.textContaining('默认关。'), findsNothing);

    await tester.enterText(helpSearchField(), '远程连接');
    await tester.pumpAndSettle();
    expect(find.textContaining('远程连接(实验),默认开启'), findsOneWidget);

    // 折叠与执行过程：次级输出已改为可折叠。
    await tester.enterText(helpSearchField(), '折叠与执行过程');
    await tester.pumpAndSettle();
    expect(find.textContaining('次级输出（默认收起'), findsOneWidget);
    expect(find.textContaining('次级输出（直接展示）'), findsNothing);

    // 输入区外观：弹出卡片已是不透明卡面，不受透明度滑条影响。
    await tester.enterText(helpSearchField(), '输入区外观与壁纸');
    await tester.pumpAndSettle();
    expect(find.textContaining('不受透明度滑条影响'), findsOneWidget);
  });
}
