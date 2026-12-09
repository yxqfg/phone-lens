// 更新弹窗(showUpdateDialog)布局/字号回归测试。
//
// 背景(2026-12):旧实现把「今日忽略 / 稍后再说 / 去下载」三个按钮全塞进
// AlertDialog.actions;360dp 屏弹窗可用宽约 280px,三按钮需要约 292px,
// OverflowBar 自动竖排成三行右对齐。改为:标题行右侧 X(关闭)+ actions
// 只留两个按钮;changelog 改 GptMarkdown 渲染并把 ### 从默认 24sp 压到 13sp。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:gpt_markdown/gpt_markdown.dart';
import 'package:lens_mate/core/update_check.dart';

const _changelog = '''
### Added
- 更新说明支持 markdown 渲染
- 弹窗按钮不再竖排

### Fixed
修复若干问题，详见 [发布页](https://example.com)。
''';

UpdateInfo _info({String changelog = _changelog}) => UpdateInfo(
      currentVersion: '1.0.0',
      latestVersion: '1.2.3',
      changelog: changelog,
      downloadUrl: 'https://gitee.com/qianfengbingtang/phone-lens/releases',
    );

/// Pumps a host page whose button opens the dialog, then opens it.
Future<void> _openDialog(
  WidgetTester tester, {
  Future<void> Function()? onSnoozeToday,
  String changelog = _changelog,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (ctx) => Center(
            child: ElevatedButton(
              onPressed: () {
                // Dialog is fire-and-forget in production call sites too.
                showUpdateDialog(
                  ctx,
                  _info(changelog: changelog),
                  onSnoozeToday: onSnoozeToday,
                );
              },
              child: const Text('open'),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
}

/// Effective style of the first text span containing [needle], accumulating
/// inherited styles from the root TextSpan down (GptMarkdown renders RichText,
/// where `find.text` alone gives no style).
TextStyle? _effectiveStyleOf(WidgetTester tester, String needle) {
  TextStyle? search(InlineSpan span, TextStyle? inherited) {
    if (span is! TextSpan) return null;
    final effective = inherited == null
        ? span.style
        : (span.style == null ? inherited : inherited.merge(span.style));
    final text = span.text;
    if (text != null && text.contains(needle)) return effective;
    for (final child in span.children ?? const <InlineSpan>[]) {
      final hit = search(child, effective);
      if (hit != null) return hit;
    }
    return null;
  }

  for (final rich in tester.widgetList<RichText>(find.byType(RichText))) {
    final hit = search(rich.text, null);
    if (hit != null) return hit;
  }
  return null;
}

void main() {
  testWidgets('title is 18sp with a close X, actions hold only two buttons',
      (tester) async {
    await _openDialog(tester, onSnoozeToday: () async {});

    final title = tester.widget<Text>(find.text('发现新版本 v1.2.3'));
    expect(title.style?.fontSize, 18);
    expect(title.style?.fontWeight, FontWeight.w600);

    // 「稍后再说」不再是 actions 里的文字按钮,只作为 X 的 tooltip 存在。
    expect(find.byTooltip('稍后再说'), findsOneWidget);
    expect(find.widgetWithText(TextButton, '稍后再说'), findsNothing);

    expect(find.widgetWithText(TextButton, '今日忽略'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, '去下载'), findsOneWidget);
    // 今日忽略是唯一 TextButton(FilledButton/IconButton 均不是 TextButton),
    // 第三个文字按钮已彻底移除。
    expect(find.byType(TextButton), findsOneWidget);
  });

  testWidgets('version line is 12sp and download icon is 16dp',
      (tester) async {
    await _openDialog(tester, onSnoozeToday: () async {});

    final versionLine =
        tester.widget<Text>(find.text('当前版本 v1.0.0，建议更新到最新版。'));
    expect(versionLine.style?.fontSize, 12);

    final icon = tester.widget<Icon>(find.byIcon(Icons.download));
    expect(icon.size, 16);
  });

  testWidgets('changelog renders as markdown with 13sp headings',
      (tester) async {
    await _openDialog(tester, onSnoozeToday: () async {});

    expect(find.byType(GptMarkdown), findsOneWidget);

    // `### Added`: HeadingStyle 必须覆盖默认 h3(headlineSmall 24sp)。
    final headingStyle = _effectiveStyleOf(tester, 'Added');
    expect(headingStyle, isNotNull, reason: 'heading text span not found');
    expect(headingStyle!.fontSize, 13);
    expect(headingStyle.fontWeight, FontWeight.w600);

    // 正文走 12sp / 1.55。
    final bodyStyle = _effectiveStyleOf(tester, '弹窗按钮不再竖排');
    expect(bodyStyle, isNotNull, reason: 'body text span not found');
    expect(bodyStyle!.fontSize, 12);
    expect(bodyStyle.height, 1.55);
  });

  testWidgets('tapping the close X dismisses the dialog', (tester) async {
    await _openDialog(tester, onSnoozeToday: () async {});

    expect(find.text('发现新版本 v1.2.3'), findsOneWidget);
    await tester.tap(find.byTooltip('稍后再说'));
    await tester.pumpAndSettle();

    expect(find.text('发现新版本 v1.2.3'), findsNothing);
    expect(find.byType(GptMarkdown), findsNothing);
    expect(find.text('open'), findsOneWidget);
  });

  testWidgets('task-list changelog does not hit the Material checkbox crash',
      (tester) async {
    // gpt_markdown 1.4.1 的默认 Checkbox 在 Text.rich 里找不到 Material 会抛
    // 异常(work_screen 同款地雷);更新说明里出现 `- [ ]` 时必须存活。
    await _openDialog(
      tester,
      onSnoozeToday: () async {},
      changelog: '### Done\n- [x] 已完成\n- [ ] 未完成\n',
    );

    expect(tester.takeException(), isNull);
    expect(find.byIcon(Icons.check_box), findsOneWidget);
    expect(find.byIcon(Icons.check_box_outline_blank), findsOneWidget);
  });

  testWidgets('at 360dp the two action buttons stay on one row',
      (tester) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await _openDialog(tester, onSnoozeToday: () async {});

    // The old three-button OverflowBar wrapped into three right-aligned rows
    // at this width; the dialog must lay out without overflow now.
    expect(tester.takeException(), isNull);
    final snoozeY = tester.getCenter(find.text('今日忽略')).dy;
    final downloadY = tester.getCenter(find.text('去下载')).dy;
    expect((snoozeY - downloadY).abs(), lessThan(1.0),
        reason: '今日忽略 and 去下载 should share one row');
  });

  testWidgets('without onSnoozeToday the snooze button is absent',
      (tester) async {
    await _openDialog(tester);

    expect(find.text('今日忽略'), findsNothing);
    expect(find.widgetWithText(FilledButton, '去下载'), findsOneWidget);
    expect(find.byTooltip('稍后再说'), findsOneWidget);
  });
}
