// B 批「壁纸」基础设施测试（壁纸只在工作会话流内生效）。
//
// 覆盖：
// 1. LensStore 的 wallpaperPath / wallpaperDim（默认值、key 字面量、跨实例
//    读回、null 删除、0..0.7 clamp）；
// 2. installWallpaper 的裁切纯函数（居中、宽高比、不放大、尺寸上限）；
// 3. installWallpaper / removeWallpaper 的落盘（临时目录，不依赖真实
//    path_provider 目录）；
// 4. AppBackdrop 无壁纸 = 纯色层，有壁纸 = Image.file + 遮罩 alpha。
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lens_mate/core/api.dart';
import 'package:lens_mate/core/global_link.dart';
import 'package:lens_mate/core/wallpaper.dart';
import 'package:lens_mate/ui/app_backdrop.dart';
import 'package:lens_mate/ui/theme_tokens.dart';

/// Small in-memory source photo encoded as PNG (100×200 by default).
Uint8List _sourcePng({int width = 100, int height = 200, bool centerRedDot = false}) {
  final image = img.Image(width: width, height: height);
  for (var y = 0; y < height; y++) {
    for (var x = 0; x < width; x++) {
      image.setPixelRgb(
        x,
        y,
        x * 255 ~/ width,
        y * 255 ~/ height,
        128,
      );
    }
  }
  if (centerRedDot) {
    // A red square exactly in the middle: survives a CENTERED crop, and its
    // absence would prove the crop went off-center.
    final half = (width < height ? width : height) ~/ 10;
    img.fillRect(
      image,
      x1: width ~/ 2 - half,
      y1: height ~/ 2 - half,
      x2: width ~/ 2 + half,
      y2: height ~/ 2 + half,
      color: img.ColorRgb8(255, 0, 0),
    );
  }
  return Uint8List.fromList(img.encodePng(image));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<LensStore> makeStore([Map<String, Object> seed = const {}]) async {
    SharedPreferences.setMockInitialValues(Map<String, Object>.from(seed));
    return LensStore(await SharedPreferences.getInstance());
  }

  setUp(() {
    globalWallpaperPath.value = null;
    globalWallpaperDim.value = LensStore.wallpaperDimDefault;
  });

  tearDown(() {
    globalWallpaperPath.value = null;
    globalWallpaperDim.value = LensStore.wallpaperDimDefault;
  });

  // ── LensStore ─────────────────────────────────────────────────────────────

  group('LensStore 壁纸偏好', () {
    test('默认值：无壁纸 / 遮罩 0.50（2026-12-12 从 0.25 调到 50%）', () async {
      final store = await makeStore();
      expect(store.wallpaperPath, isNull);
      expect(store.wallpaperDim, 0.50);
      expect(LensStore.wallpaperDimDefault, 0.50);
    });

    test('key 字面量固定，显式值跨实例读回', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final prefs = await SharedPreferences.getInstance();
      final store = LensStore(prefs);
      await store.setWallpaperPath('/data/user/0/app/files/wallpaper/wallpaper.jpg');
      await store.setWallpaperDim(0.5);
      expect(
        prefs.getString('lens.wallpaperPath'),
        '/data/user/0/app/files/wallpaper/wallpaper.jpg',
      );
      expect(prefs.getDouble('lens.wallpaperDim'), 0.5);

      final reread = LensStore(prefs);
      expect(reread.wallpaperPath,
          '/data/user/0/app/files/wallpaper/wallpaper.jpg');
      expect(reread.wallpaperDim, 0.5);
    });

    test('setWallpaperPath(null) 删除 key；空串也读作 null', () async {
      SharedPreferences.setMockInitialValues(
          <String, Object>{'lens.wallpaperPath': '/x/wallpaper.jpg'});
      final prefs = await SharedPreferences.getInstance();
      final store = LensStore(prefs);
      expect(store.wallpaperPath, '/x/wallpaper.jpg');
      await store.setWallpaperPath(null);
      expect(prefs.containsKey('lens.wallpaperPath'), isFalse);
      expect(store.wallpaperPath, isNull);

      SharedPreferences.setMockInitialValues(
          <String, Object>{'lens.wallpaperPath': ''});
      final empty = LensStore(await SharedPreferences.getInstance());
      expect(empty.wallpaperPath, isNull);
    });

    test('遮罩写入 clamp 0..0.7', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final prefs = await SharedPreferences.getInstance();
      final store = LensStore(prefs);
      await store.setWallpaperDim(2.0);
      expect(prefs.getDouble('lens.wallpaperDim'), 0.7);
      expect(store.wallpaperDim, 0.7);
      await store.setWallpaperDim(-1.0);
      expect(store.wallpaperDim, 0.0);
      await store.setWallpaperDim(0.6);
      expect(store.wallpaperDim, 0.6);
      // 存量越界值（老版本写坏）读取时同样收紧。
      SharedPreferences.setMockInitialValues(
          <String, Object>{'lens.wallpaperDim': 0.95});
      final legacy = LensStore(await SharedPreferences.getInstance());
      expect(legacy.wallpaperDim, 0.7);
    });
  });

  // ── cropWallpaperBytes（纯函数） ─────────────────────────────────────────

  group('cropWallpaperBytes', () {
    test('aspect 1.0：100×200 居中裁成正方形并缩到 targetWidth', () {
      final out = cropWallpaperBytes(
        _sourcePng(width: 100, height: 200),
        aspectRatio: 1.0,
        targetWidth: 50,
      );
      final decoded = img.decodeImage(out)!;
      expect(decoded.width, 50);
      expect(decoded.height, 50);
    });

    test('aspect 2.0：输出宽是高的 2 倍', () {
      final out = cropWallpaperBytes(
        _sourcePng(width: 100, height: 200),
        aspectRatio: 2.0,
        targetWidth: 40,
      );
      final decoded = img.decodeImage(out)!;
      expect(decoded.width, 40);
      expect(decoded.height, 20);
      expect(decoded.width, decoded.height * 2);
    });

    test('targetWidth 大于裁切结果：不放大', () {
      final out = cropWallpaperBytes(
        _sourcePng(width: 100, height: 200),
        aspectRatio: 1.0,
        targetWidth: 500,
      );
      final decoded = img.decodeImage(out)!;
      expect(decoded.width, 100, reason: '输出不得超过原图/裁切宽度');
      expect(decoded.height, 100);
    });

    test('居中裁切：中心红块保留在输出中心', () {
      final out = cropWallpaperBytes(
        _sourcePng(width: 200, height: 100, centerRedDot: true),
        aspectRatio: 1.0,
        targetWidth: 100,
      );
      final decoded = img.decodeImage(out)!;
      final p = decoded.getPixel(decoded.width ~/ 2, decoded.height ~/ 2);
      expect(p.r, greaterThan(180), reason: '中心标记必须落在输出中心');
      expect(p.g, lessThan(80));
      expect(p.b, lessThan(80));
    });

    test('无法解码的字节抛 FormatException', () {
      expect(
        () => cropWallpaperBytes(
          Uint8List.fromList(<int>[1, 2, 3, 4, 5]),
          aspectRatio: 1.0,
          targetWidth: 10,
        ),
        throwsFormatException,
      );
    });

    test('非法 aspectRatio 抛 ArgumentError', () {
      expect(
        () => cropWallpaperBytes(
          _sourcePng(),
          aspectRatio: 0,
          targetWidth: 10,
        ),
        throwsArgumentError,
      );
    });
  });

  // ── installWallpaper / removeWallpaper（临时目录落盘） ───────────────────

  group('installWallpaper 落盘', () {
    test('写入 wallpaper/wallpaper_<时间戳>.jpg，重复安装换新路径并清掉旧文件', () async {
      final tmp = Directory.systemTemp.createTempSync('phonelens_wallpaper_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });
      // A legacy fixed-name leftover must be swept by the next install.
      final dir = Directory('${tmp.path}/$wallpaperDirName')
        ..createSync(recursive: true);
      final legacy = File('${dir.path}/wallpaper.jpg')
        ..writeAsBytesSync(<int>[1, 2, 3]);

      final first = await installWallpaper(
        _sourcePng(width: 100, height: 200),
        aspectRatio: 1.0,
        targetWidth: 48,
        targetDir: tmp,
      );
      expect(first.existsSync(), isTrue);
      expect(first.parent.path.endsWith(wallpaperDirName), isTrue);
      expect(first.path.endsWith(wallpaperFileExtension), isTrue);
      expect(legacy.existsSync(), isFalse, reason: '旧固定名文件必须被清掉');
      final firstDecoded = img.decodeImage(first.readAsBytesSync())!;
      expect(firstDecoded.width, 48);
      expect(firstDecoded.height, 48);

      // Second install: a NEW path (ImageCache is keyed by path, so reusing
      // one would keep showing the old bitmap) and the first file is gone.
      final second = await installWallpaper(
        _sourcePng(width: 200, height: 100),
        aspectRatio: 2.0,
        targetWidth: 40,
        targetDir: tmp,
      );
      expect(second.path, isNot(first.path));
      expect(first.existsSync(), isFalse, reason: '旧壁纸文件必须被删除');
      final secondDecoded = img.decodeImage(second.readAsBytesSync())!;
      expect(secondDecoded.width, 40);
      expect(secondDecoded.height, 20);
      expect(
        dir.listSync().whereType<File>().map((f) => f.uri.pathSegments.last).toList(),
        <String>[second.uri.pathSegments.last],
        reason: '目录里只应剩当前这一张壁纸',
      );

      await removeWallpaper(targetDir: tmp);
      expect(second.existsSync(), isFalse);
      // Removing again is a no-op, not a throw.
      await removeWallpaper(targetDir: tmp);
    });
  });

  // ── AppBackdrop（会话页复用） ────────────────────────────────────────────

  group('AppBackdrop', () {
    testWidgets('无壁纸：铺主题实色，不渲染壁纸图片', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: AppBackdrop(
            child: Scaffold(body: const Text('页面内容')),
          ),
        ),
      );
      expect(find.byKey(AppBackdrop.solidKey), findsOneWidget);
      expect(find.byKey(AppBackdrop.imageKey), findsNothing);
      expect(find.text('页面内容'), findsOneWidget);
      final solid =
          tester.widget<ColoredBox>(find.byKey(AppBackdrop.solidKey));
      expect(solid.color, PLColors.light().scaffoldBg,
          reason: '无壁纸时必须与既有 scaffoldBg 完全等价');
    });

    testWidgets('有壁纸：渲染 Image.file，遮罩跟随主题（亮色白提亮、暗色黑压暗）',
        (tester) async {
      final tmp = Directory.systemTemp.createTempSync('phonelens_backdrop_');
      addTearDown(() {
        globalWallpaperPath.value = null;
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });
      final file = File('${tmp.path}/wallpaper.jpg')
        ..writeAsBytesSync(_sourcePng(width: 2, height: 2));

      globalWallpaperPath.value = file.path;
      globalWallpaperDim.value = 0.4;
      await tester.pumpWidget(
        MaterialApp(
          home: AppBackdrop(
            child: Scaffold(body: const Text('页面内容')),
          ),
        ),
      );

      expect(find.byKey(AppBackdrop.imageKey), findsOneWidget);
      final image = tester.widget<Image>(find.byKey(AppBackdrop.imageKey));
      // cacheWidth wraps FileImage in a ResizeImage — the file provider is
      // still underneath, decoded at the screen's physical width.
      final provider = image.image;
      expect(provider, isA<ResizeImage>());
      expect((provider as ResizeImage).imageProvider, isA<FileImage>());
      expect(find.text('页面内容'), findsOneWidget,
          reason: '页面内容必须叠在壁纸之上');

      final scrim = tester.widget<ColoredBox>(find.byKey(AppBackdrop.scrimKey));
      // 2026-12-12 晚：遮罩跟随主题。亮色用白色提亮（0.4 → 0.32），
      // 深色壁纸也能变成浅底；暗色用黑色压暗（滑条原值）。
      expect(scrim.color.a, closeTo(0.32, 0.01), reason: '亮色档 = dim * 0.8');
      expect(scrim.color.r, 1.0, reason: '亮色档用白色遮罩提亮');

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: AppBackdrop(
            child: Scaffold(body: const Text('页面内容')),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300)); // 等 AnimatedTheme 切换
      final darkScrim =
          tester.widget<ColoredBox>(find.byKey(AppBackdrop.scrimKey));
      expect(darkScrim.color.a, closeTo(0.4, 0.01),
          reason: '暗色档 = 用户滑条原值');
      expect(darkScrim.color.r, 0.0, reason: '暗色档用黑色遮罩压暗');
    });

    testWidgets('路径存在但文件已删除：回退纯色，水印照常显示', (tester) async {
      final tmp = Directory.systemTemp.createTempSync('phonelens_backdrop_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });
      globalWallpaperPath.value = '${tmp.path}/missing.jpg';
      await tester.pumpWidget(
        MaterialApp(
          home: AppBackdrop(
            child: Scaffold(body: const Text('页面内容')),
          ),
        ),
      );
      expect(find.byKey(AppBackdrop.imageKey), findsNothing);
      final solid =
          tester.widget<ColoredBox>(find.byKey(AppBackdrop.solidKey));
      expect(solid.color, PLColors.light().scaffoldBg);
    });
  });
}
