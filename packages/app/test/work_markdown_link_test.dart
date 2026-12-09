import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lens_mate/features/work/work_screen.dart'
    show openWorkMarkdownLinkForTest, workMarkdownForTest, workMarkdownLinkUri;

void main() {
  group('workMarkdownLinkUri 白名单', () {
    test('放行 http/https 且 host 非空的地址', () {
      expect(
        workMarkdownLinkUri('https://example.com/a')?.toString(),
        'https://example.com/a',
      );
      expect(
        workMarkdownLinkUri('http://example.com')?.toString(),
        'http://example.com',
      );
      // 两端空白先 trim,再解析。
      expect(
        workMarkdownLinkUri('  https://example.com/x  ')?.host,
        'example.com',
      );
    });

    test('拒绝非 http(s) scheme 与无效地址', () {
      for (final raw in <String>[
        'javascript:alert(1)',
        'file:///C:/x',
        'intent://scan/#Intent;scheme=zxing;end',
        'mailto:a@b.c',
        'tel:123',
        'data:text/plain,hi',
        '/relative/path',
        'https://',
        '',
        '   ',
      ]) {
        expect(workMarkdownLinkUri(raw), isNull, reason: raw);
      }
    });
  });

  group('openWorkMarkdownLinkForTest', () {
    test('合法链接交给注入的 launch,并原样返回成功', () async {
      final calls = <Uri>[];
      final ok = await openWorkMarkdownLinkForTest(
        'https://example.com/a',
        launch: (uri) async {
          calls.add(uri);
          return true;
        },
      );
      expect(ok, isTrue);
      expect(calls.single.host, 'example.com');
      expect(calls.single.path, '/a');
    });

    test('launch 返回 false 时报告失败', () async {
      final ok = await openWorkMarkdownLinkForTest(
        'https://example.com/a',
        launch: (_) async => false,
      );
      expect(ok, isFalse);
    });

    test('launch 抛异常时吞掉并报告失败', () async {
      final ok = await openWorkMarkdownLinkForTest(
        'https://example.com/a',
        launch: (_) async => throw StateError('no browser'),
      );
      expect(ok, isFalse);
    });

    test('非法 scheme 不会调用 launch', () async {
      var called = false;
      final ok = await openWorkMarkdownLinkForTest(
        'javascript:alert(1)',
        launch: (_) async {
          called = true;
          return true;
        },
      );
      expect(ok, isFalse);
      expect(called, isFalse);
    });
  });

  testWidgets('SelectionArea 内的 Markdown 链接可以点击', (tester) async {
    String? opened;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SelectionArea(
            child: workMarkdownForTest(
              '[点它](https://example.com/a)',
              Brightness.light,
              onLinkTap: (url, _) => opened = url,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('点它', findRichText: true));
    await tester.pumpAndSettle();

    expect(opened, 'https://example.com/a');
  });
}
