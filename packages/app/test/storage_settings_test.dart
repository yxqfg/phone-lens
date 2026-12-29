// 存储管理页(设置 → 存储管理):分类统计 + 分类清理。
// - formatBytes / measureDir / measureQueueDir 是页面的纯函数面;
// - widget 用例注入 scanOverride / clearDownloadsOverride,验证分类渲染与
//   「清理工作下载」链路(确认弹窗 → 动作 → 重扫归零)。不碰真实目录 IO,
//   避免 FakeAsync 与文件系统 Future 互相等待。
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lens_mate/core/api.dart';
import 'package:lens_mate/features/settings/storage_settings_page.dart';

Future<LensStore> makeStore() async {
  SharedPreferences.setMockInitialValues(<String, Object>{});
  final prefs = await SharedPreferences.getInstance();
  return LensStore(prefs);
}

/// 8 个分类行 + 合计卡 + 说明文案超过默认 800x600 视口;底部行不 build
/// 会让 find/tap 落空。统一用真机比例的纵向视口。
void useTallViewport(WidgetTester tester) {
  tester.view.physicalSize = const Size(1000, 2600);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}

void main() {
  group('formatBytes', () {
    test('B / KB / MB 三档与四舍五入', () {
      expect(formatBytes(0), '0 B');
      expect(formatBytes(999), '999 B');
      expect(formatBytes(1024), '1.0 KB');
      expect(formatBytes(1536), '1.5 KB');
      expect(formatBytes(1024 * 1024), '1.0 MB');
      expect(formatBytes((1.5 * 1024 * 1024).round()), '1.5 MB');
    });
  });

  group('measureDir', () {
    test('累计文件字节与文件数;子目录递归;不存在目录返回 0', () async {
      final tmp = await Directory.systemTemp.createTemp('storage_measure_');
      try {
        File('${tmp.path}/a.bin')..createSync(recursive: true)..writeAsBytesSync(List.filled(10, 0));
        File('${tmp.path}/sub/b.bin')..createSync(recursive: true)..writeAsBytesSync(List.filled(20, 0));
        final r = await measureDir(tmp);
        expect(r.$1, 30);
        expect(r.$2, 2);
        final missing = await measureDir(Directory('${tmp.path}/nope'));
        expect(missing.$1, 0);
        expect(missing.$2, 0);
      } finally {
        await tmp.delete(recursive: true);
      }
    });
  });

  group('measureQueueDir', () {
    test('排除常驻的 queue.json 元数据:空队列就是 0 项', () async {
      final tmp = await Directory.systemTemp.createTemp('queue_measure_');
      try {
        File('${tmp.path}/queue.json').writeAsStringSync('[]');
        final empty = await measureQueueDir(tmp);
        expect(empty.$1, 0, reason: 'queue.json 不计入待传字节');
        expect(empty.$2, 0, reason: 'queue.json 不计入待传文件数(用户实测 bug)');

        File('${tmp.path}/a.jpg').writeAsBytesSync(List.filled(100, 0));
        final one = await measureQueueDir(tmp);
        expect(one.$1, 100);
        expect(one.$2, 1);
      } finally {
        await tmp.delete(recursive: true);
      }
    });
  });

  testWidgets('分类条目渲染 + 清理工作下载后归零', (tester) async {
    useTallViewport(tester);
    var stats = const StorageStats(cacheBytes: 100, cacheComputers: 1, downloadBytes: 200, downloadFiles: 1);
    var cleared = false;
    final store = await makeStore();

    await tester.pumpWidget(
      MaterialApp(
        home: StorageSettingsPage(
          store: store,
          onChanged: () {},
          scanOverride: () async => stats,
          clearDownloadsOverride: () async {
            cleared = true;
            stats = const StorageStats(cacheBytes: 100, cacheComputers: 1);
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('存储管理'), findsOneWidget);
    expect(find.text('工作会话缓存'), findsOneWidget);
    expect(find.textContaining('1 台电脑'), findsOneWidget);
    expect(find.text('工作下载'), findsOneWidget);
    expect(find.textContaining('1 个文件'), findsOneWidget);
    expect(find.text('300 B'), findsOneWidget, reason: '100 + 200 = 300 B 合计');

    final downloadTile = find.widgetWithText(ListTile, '工作下载');
    await tester.tap(find.descendant(of: downloadTile, matching: find.widgetWithText(TextButton, '清理')));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    await tester.tap(find.descendant(of: find.byType(AlertDialog), matching: find.widgetWithText(TextButton, '清理')));
    await tester.pumpAndSettle();

    expect(cleared, isTrue, reason: '确认后应执行清理动作');
    expect(find.textContaining('0 个文件 · 会话里下载到本机的产物'), findsOneWidget);
    // 合计卡与行内各显示一次 100 B(行内字节数是本轮新增)
    expect(find.text('100 B'), findsNWidgets(2), reason: '重扫后只剩缓存 100 B');
  });

  testWidgets('清理其他应用文件:删 flutter_assets,保留业务目录与壁纸', (tester) async {
    useTallViewport(tester);
    // testWidgets 的 FakeAsync 不驱动真实 IO Future:目录与文件全部同步
    // 创建/删除,避免 await createTemp 永不完成(did not complete)。
    final tmp = Directory('${Directory.systemTemp.path}/storage_other_${DateTime.now().microsecondsSinceEpoch}')
      ..createSync(recursive: true);
    addTearDown(() {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });
    File('${tmp.path}/flutter_assets/x.bin')
      ..createSync(recursive: true)
      ..writeAsBytesSync(List.filled(500, 0));
    File('${tmp.path}/upload_queue/q.jpg')
      ..createSync(recursive: true)
      ..writeAsBytesSync(List.filled(50, 0));
    File('${tmp.path}/history/h.jpg')
      ..createSync(recursive: true)
      ..writeAsBytesSync(List.filled(30, 0));
    // 2026-12-27 用户实测:旧版会把这个目录一起删掉,壁纸凭空消失。
    File('${tmp.path}/wallpaper/w.jpg')
      ..createSync(recursive: true)
      ..writeAsBytesSync(List.filled(80, 0));
    final store = await makeStore();

    await tester.pumpWidget(
      MaterialApp(
        home: StorageSettingsPage(
          store: store,
          onChanged: () {},
          scanOverride: () async => const StorageStats(otherBytes: 500, otherFiles: 1),
          docsDirOverride: () async => tmp,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('其他应用文件'), findsOneWidget);

    final tile = find.widgetWithText(ListTile, '其他应用文件');
    await tester.tap(find.descendant(of: tile, matching: find.widgetWithText(TextButton, '清理')));
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(of: find.byType(AlertDialog), matching: find.widgetWithText(TextButton, '清理')));
    await tester.pumpAndSettle();

    expect(Directory('${tmp.path}/flutter_assets').existsSync(), isFalse, reason: '历史资源副本应被删除');
    expect(Directory('${tmp.path}/upload_queue').existsSync(), isTrue, reason: '业务目录必须保留');
    expect(Directory('${tmp.path}/history').existsSync(), isTrue, reason: '业务目录必须保留');
    expect(Directory('${tmp.path}/wallpaper').existsSync(), isTrue,
        reason: '壁纸是用户资产,清理其他应用文件不得删除');
  });

  testWidgets('系统缓存行:显示字节数,清理只清内容保留目录', (tester) async {
    useTallViewport(tester);
    final cacheDir = Directory('${Directory.systemTemp.path}/storage_cache_${DateTime.now().microsecondsSinceEpoch}')
      ..createSync(recursive: true);
    addTearDown(() {
      if (cacheDir.existsSync()) cacheDir.deleteSync(recursive: true);
    });
    File('${cacheDir.path}/550e8400-e29b-41d4-a716-446655440000/copy.jpg')
      ..createSync(recursive: true)
      ..writeAsBytesSync(List.filled(120, 0));
    File('${cacheDir.path}/CAP9.jpg')
      ..createSync(recursive: true)
      ..writeAsBytesSync(List.filled(80, 0));
    final store = await makeStore();

    await tester.pumpWidget(
      MaterialApp(
        home: StorageSettingsPage(
          store: store,
          onChanged: () {},
          scanOverride: () async => const StorageStats(sysCacheBytes: 2048, sysCacheFiles: 2),
          cacheDirOverride: () async => cacheDir,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('系统缓存'), findsOneWidget);
    // 合计卡与行内各一次
    expect(find.text('2.0 KB'), findsNWidgets(2), reason: '每行右侧直接显示字节数');

    final tile = find.widgetWithText(ListTile, '系统缓存');
    await tester.tap(find.descendant(of: tile, matching: find.widgetWithText(TextButton, '清理')));
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(of: find.byType(AlertDialog), matching: find.widgetWithText(TextButton, '清理')));
    await tester.pumpAndSettle();

    expect(cacheDir.existsSync(), isTrue, reason: 'cache 目录本身必须保留');
    expect(cacheDir.listSync(), isEmpty, reason: '缓存内容应被清空');
  });

  testWidgets('系统数据行只展示,不提供清理入口', (tester) async {
    useTallViewport(tester);
    final store = await makeStore();
    await tester.pumpWidget(
      MaterialApp(
        home: StorageSettingsPage(
          store: store,
          onChanged: () {},
          scanOverride: () async => const StorageStats(frameworkBytes: 4096, frameworkFiles: 3),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('系统数据'), findsOneWidget);
    expect(find.text('4.0 KB'), findsNWidgets(2));
    final tile = find.widgetWithText(ListTile, '系统数据');
    expect(
      find.descendant(of: tile, matching: find.widgetWithText(TextButton, '清理')),
      findsNothing,
      reason: '框架数据不提供清理入口',
    );
  });
}
