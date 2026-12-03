import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lens_mate/core/api.dart' show LensStore;
import 'package:lens_mate/features/work/work_screen.dart';
import 'package:lens_mate/features/work/work_store.dart';

void main() {
  final work = WorkStore.instance;

  tearDown(() {
    work.agentRunning.value = false;
    work.streamingText.value = '';
    work.detach();
  });

  testWidgets('输出中的回底亮弧完全绘制在按钮圆内', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final lens = LensStore(await SharedPreferences.getInstance());
    await tester.pumpWidget(
      MaterialApp(
        home: MediaQuery(
          data: const MediaQueryData(disableAnimations: true),
          child: WorkScreen(store: lens),
        ),
      ),
    );
    work.subscribe('S');
    for (var i = 0; i < 8; i++) {
      work.debugIngestEventForTest({
        'type': 'user/message',
        'seq': i,
        'time': 1700000000000 + i,
        'data': {
          'content': [
            {'type': 'text', 'text': '撑出滚动距离的历史消息 $i ' * 3},
          ],
          'source': {'kind': 'user', 'rpcId': 'r$i'},
          'role': 'user',
          'id': 'r$i',
        },
      });
    }
    work.agentRunning.value = true;
    await tester.pumpAndSettle();
    await tester.drag(find.byType(ListView), const Offset(0, 120));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.arrow_downward), findsOneWidget);

    final customPaint = tester.widget<CustomPaint>(
      find.descendant(
        of: find.byWidgetPredicate(
          (w) => w.runtimeType.toString() == '_ScrollToBottomButton',
        ),
        matching: find.byWidgetPredicate(
          (w) =>
              w is CustomPaint &&
              w.painter.runtimeType.toString() == '_BottomGlowArcPainter',
        ),
      ),
    );
    final recorder = ui.PictureRecorder();
    customPaint.painter!.paint(Canvas(recorder), const Size(52, 52));
    // Widget 测试处于 FakeAsync，异步 GPU 回读不会自动完成；用同步 API。
    final picture = recorder.endRecording();
    final image = picture.toImageSync(52, 52);
    await tester.runAsync(() async {
      final bytes = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      expect(bytes, isNotNull);

      var paintedInside = 0;
      var maxRadiusSquared = 0.0;
      for (var y = 0; y < 52; y++) {
        for (var x = 0; x < 52; x++) {
          final alpha = bytes!.getUint8((y * 52 + x) * 4 + 3);
          if (alpha == 0) continue;
          // 外框中心 (26,26)，按钮半径 20；外缘以外必须完全透明。
          final dx = x + 0.5 - 26;
          final dy = y + 0.5 - 26;
          final distanceSquared = dx * dx + dy * dy;
          if (distanceSquared > maxRadiusSquared) {
            maxRadiusSquared = distanceSquared;
          }
          paintedInside++;
        }
      }
      image.dispose();
      picture.dispose();
      expect(paintedInside, greaterThan(0), reason: '按钮内部应存在旋转亮弧');
      // 像素中心落在按钮圆外最多 0.8dp，属于 40dp 圆的抗锯齿过渡；
      // 旧实现半径 23dp，亮弧外缘约 24.1dp，会稳定超过本阈值。
      expect(
        math.sqrt(maxRadiusSquared),
        lessThanOrEqualTo(20.8),
        reason: '亮弧外缘必须贴着按钮圆内缘，不得像旧半径一样明显越界',
      );
    });
  });
}
