// Markdown 图片目标归一化（markdown_image.dart 纯函数）：
// 模型回复里的图片目标形态很杂——Windows 绝对路径、POSIX 绝对路径、相对路径、
// 尖括号包裹、百分号编码、file: URI、远程 URL、data: URI。这里锁住分类与
// 归一化口径，防止某一种形态再被交给 NetworkImage（灰色破图的根因）。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lens_mate/features/work/markdown_image.dart';
import 'package:lens_mate/features/work/work_screen.dart';

void main() {
  MarkdownImageKind kindOf(String raw) => resolveMarkdownImageTarget(raw).kind;
  String valueOf(String raw) => resolveMarkdownImageTarget(raw).value;

  group('远程与内联', () {
    test('http(s) 保持原样（remote）', () {
      expect(kindOf('https://a.example/b.png'), MarkdownImageKind.remote);
      expect(valueOf('https://a.example/b.png'), 'https://a.example/b.png');
      expect(kindOf('http://a.example/b.png'), MarkdownImageKind.remote);
      // 尖括号包裹（plusparse 之外的防御）
      expect(valueOf('<https://a.example/b c.png>'), 'https://a.example/b c.png');
    });

    test('data:image 走 memory；非图片 data: 判无效', () {
      expect(kindOf('data:image/png;base64,iVBORw0KGgo='), MarkdownImageKind.data);
      expect(kindOf('data:text/plain,hello'), MarkdownImageKind.invalid);
    });

    test('其它 scheme 交给 NetworkImage（remote）', () {
      expect(kindOf('ftp://a/b.png'), MarkdownImageKind.remote);
    });
  });

  group('本地路径', () {
    test('Windows 绝对路径：反斜杠归一成正斜杠', () {
      expect(kindOf(r'C:\Users\Lenovo\Desktop\dsh-workspace\sigmoid.png'), MarkdownImageKind.local);
      expect(valueOf(r'C:\Users\Lenovo\Desktop\dsh-workspace\sigmoid.png'),
          'C:/Users/Lenovo/Desktop/dsh-workspace/sigmoid.png');
      // 小写盘符同样不能被当成 scheme
      expect(valueOf(r'c:\users\lenovo\a.png'), 'c:/users/lenovo/a.png');
    });

    test('POSIX 绝对路径 / 相对路径 / ~ 都按本地', () {
      expect(valueOf('/home/u/a.png'), '/home/u/a.png');
      expect(valueOf('./demo.png'), './demo.png');
      expect(valueOf('images/ECG-1.png'), 'images/ECG-1.png');
      expect(valueOf(r'images\ECG-1.png'), 'images/ECG-1.png');
      expect(valueOf('~/pics/a.png'), '~/pics/a.png');
    });

    test('百分号解码恰好一次；malformed 不抛错', () {
      expect(valueOf('images/MK%20logo.png'), 'images/MK logo.png');
      expect(valueOf('images/MK logo.png'), 'images/MK logo.png');
      expect(valueOf('a%zz.png'), 'a%zz.png');
    });

    test('file: URI：Windows 与 POSIX 两种形态', () {
      expect(valueOf('file:///C:/a/b.png'), 'C:/a/b.png');
      expect(valueOf('file:///home/u/a.png'), '/home/u/a.png');
      expect(valueOf('file:///C:/a/b%20c.png'), 'C:/a/b c.png');
    });

    test('UNC 共享判无效（host containment 不会允许）', () {
      expect(kindOf('file://server/share/a.png'), MarkdownImageKind.invalid);
    });
  });

  test('空串与锚点判无效', () {
    expect(kindOf(''), MarkdownImageKind.invalid);
    expect(kindOf('   '), MarkdownImageKind.invalid);
    expect(kindOf('#image'), MarkdownImageKind.invalid);
  });

  group('渲染接线（GptMarkdown.imageBuilder）', () {
    Future<void> pumpMarkdown(WidgetTester tester, String md) async {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: SingleChildScrollView(child: workMarkdownForTest(md, Brightness.light))),
      ));
      await tester.pumpAndSettle();
    }

    testWidgets('本地路径走回源分支：未连接时显示可重试占位而不是灰框', (tester) async {
      await pumpMarkdown(tester, r'![曲线](C:\Users\Lenovo\Desktop\dsh-workspace\sigmoid.png)');
      expect(find.text('图片不可用'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);
    });

    testWidgets('无效目标显示地址占位，不触发网络', (tester) async {
      await pumpMarkdown(tester, '![x](#anchor)');
      expect(find.text('无法识别的图片地址'), findsOneWidget);
    });
  });
}
