// 思考深度条(ThinkingDepthBar)回归测试。
//
// 用户验收后要求:
// - 轨道内不再有任何文字(档位名改挂会话设置「模型」右侧的 chip);
// - 填充改为冷→热水平渐变色带(绿→黄→橙→红→紫),档位越高露出越热的颜色;
// - 点按 + 水平拖动都能切档;拖动过程只更新本地预览,松手才提交一次;
// - 拖动磁吸:取整到最近档位点(带迟滞),绘制位置在点位附近按曲线吸附;
// - 拖动中通过 onPreviewIndex 实时把档位推给 chip,松手/取消/失败后清预览;
// - 无 efforts 不渲染。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lens_mate/features/work/thinking_depth_bar.dart';
import 'package:lens_mate/features/work/work_store.dart';

List<WorkEffortInfo> _efforts() => <WorkEffortInfo>[
  WorkEffortInfo(id: 'low', name: '低'),
  WorkEffortInfo(id: 'medium', name: '中'),
  WorkEffortInfo(id: 'high', name: '高'),
  WorkEffortInfo(id: 'xhigh', name: '超高'),
  WorkEffortInfo(id: 'max', name: '最大'),
];

/// 宿主:模拟真实调用方——onChanged 成功后用新值重建档位条
/// (这样「ack 回写权威值 → 清预览」的时序与生产一致)。
class _BarHost extends StatefulWidget {
  const _BarHost({
    required this.efforts,
    required this.initialValue,
    required this.onChanged,
    this.onPreviewIndex,
  });

  final List<WorkEffortInfo> efforts;
  final String? initialValue;
  final Future<String?> Function(String? effort) onChanged;
  final ValueChanged<int?>? onPreviewIndex;

  @override
  State<_BarHost> createState() => _BarHostState();
}

class _BarHostState extends State<_BarHost> {
  late String? _value = widget.initialValue;

  @override
  Widget build(BuildContext context) {
    return ThinkingDepthBar(
      efforts: widget.efforts,
      value: _value,
      onPreviewIndex: widget.onPreviewIndex,
      onChanged: (effort) async {
        final err = await widget.onChanged(effort);
        if (err == null && mounted) setState(() => _value = effort);
        return err;
      },
    );
  }
}

Future<void> _pump(
  WidgetTester tester, {
  List<WorkEffortInfo>? efforts,
  String? value,
  Future<String?> Function(String? effort)? onChanged,
  ValueChanged<int?>? onPreviewIndex,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData.dark(),
      home: Scaffold(
        body: Center(
          child: SizedBox(
            width: 300,
            child: _BarHost(
              efforts: efforts ?? _efforts(),
              initialValue: value,
              onChanged: onChanged ?? (_) async => null,
              onPreviewIndex: onPreviewIndex,
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
}

Finder _insideBar(Finder matching) =>
    find.descendant(of: find.byType(ThinkingDepthBar), matching: matching);

void main() {
  group('静态色带/文案', () {
    test('labelFor:默认档、已知短名、未知 id、host name、纯 id', () {
      final efforts = _efforts();
      expect(ThinkingDepthBar.labelFor(efforts, null), 'Default');
      expect(ThinkingDepthBar.labelFor(efforts, ''), 'Default');
      expect(ThinkingDepthBar.labelFor(efforts, 'medium'), 'Medium');
      expect(ThinkingDepthBar.labelFor(efforts, 'xhigh'), 'XHigh');
      expect(ThinkingDepthBar.labelFor(efforts, 'missing'), 'missing');
      expect(
        ThinkingDepthBar.labelFor(
          <WorkEffortInfo>[WorkEffortInfo(id: 'custom', name: '自定义')],
          'custom',
        ),
        '自定义',
      );
      expect(
        ThinkingDepthBar.labelFor(
          <WorkEffortInfo>[WorkEffortInfo(id: 'custom', name: null)],
          'custom',
        ),
        'custom',
      );
    });

    test('indexForValue / labelAtIndex / colorForIndex:索引口径与 chip 同源', () {
      final efforts = _efforts();
      expect(ThinkingDepthBar.indexForValue(efforts, null), 0);
      expect(ThinkingDepthBar.indexForValue(efforts, ''), 0);
      expect(ThinkingDepthBar.indexForValue(efforts, 'low'), 1);
      expect(ThinkingDepthBar.indexForValue(efforts, 'max'), 5);
      expect(ThinkingDepthBar.indexForValue(efforts, 'missing'), 0);

      expect(ThinkingDepthBar.labelAtIndex(efforts, 0), 'Default');
      expect(ThinkingDepthBar.labelAtIndex(efforts, 1), 'Low');
      expect(ThinkingDepthBar.labelAtIndex(efforts, 5), 'Max');
      expect(ThinkingDepthBar.labelAtIndex(efforts, 99), 'Max');
      expect(
        ThinkingDepthBar.labelAtIndex(const <WorkEffortInfo>[], 3),
        'Default',
      );

      expect(
        ThinkingDepthBar.colorForIndex(efforts, 0),
        ThinkingDepthBar.palette.first,
      );
      expect(
        ThinkingDepthBar.colorForIndex(efforts, 5),
        ThinkingDepthBar.palette.last,
      );
      expect(
        ThinkingDepthBar.colorForIndex(efforts, 2),
        ThinkingDepthBar.sampleColor(2 / 5),
      );
      final light = ThinkingDepthBar.colorForIndex(
        efforts,
        5,
        dark: false,
      );
      expect(
        light.computeLuminance(),
        lessThan(ThinkingDepthBar.palette.last.computeLuminance()),
      );
    });

    test('gradient:5 个冷→热色均匀分布,低透明度版只改 alpha', () {
      final g = ThinkingDepthBar.gradient();
      expect(g.colors.length, 5);
      expect(g.stops, <double>[0.0, 0.25, 0.5, 0.75, 1.0]);
      expect(g.colors.first, ThinkingDepthBar.palette.first);
      expect(g.colors.last, ThinkingDepthBar.palette.last);

      final faint = ThinkingDepthBar.gradient(opacity: 0.18);
      for (var i = 0; i < faint.colors.length; i++) {
        expect(faint.colors[i].a, closeTo(0.18, 0.01));
        expect(faint.colors[i].r, closeTo(g.colors[i].r, 0.001));
      }
    });

    test('palette:降饱和后色相仍为绿→黄→橙→红→紫', () {
      final p = ThinkingDepthBar.palette;
      expect(p.length, 5);
      // 绿端:G 明显高于 R/B;紫端:B 高于 R。
      expect(p.first.g, greaterThan(p.first.r));
      expect(p.first.g, greaterThan(p.first.b));
      expect(p.last.b, greaterThan(p.last.r));
      expect(p.last.b, greaterThan(p.last.g));
      // 降饱和 = 每个通道都离开 0/255 的极点(不再是 34D399/F43F5E 这类
      // 高饱和霓虹色)。
      for (final c in p) {
        expect(c.r, greaterThan(0x3A / 255));
        expect(c.r, lessThan(0xE6 / 255));
      }
    });

    test('colorFor:默认档偏绿,最高档恒为紫;浅色主题压暗', () {
      final efforts = _efforts();
      final lowest = ThinkingDepthBar.colorFor(efforts, null);
      final highest = ThinkingDepthBar.colorFor(efforts, 'max');
      expect(highest, ThinkingDepthBar.palette.last);
      expect(lowest, ThinkingDepthBar.palette.first);
      expect(lowest.g, greaterThan(lowest.r), reason: '默认档是绿系');
      final medium = ThinkingDepthBar.colorFor(efforts, 'medium');
      expect(medium, ThinkingDepthBar.sampleColor(2 / 5));

      final light = ThinkingDepthBar.colorFor(efforts, 'max', dark: false);
      expect(light, isNot(highest));
      expect(light.computeLuminance(), lessThan(highest.computeLuminance()));
    });

    test('colorFor:单个档位时最高档仍为紫,默认档仍偏绿', () {
      final one = <WorkEffortInfo>[WorkEffortInfo(id: 'low', name: '低')];
      expect(ThinkingDepthBar.colorFor(one, 'low'), ThinkingDepthBar.palette.last);
      final def = ThinkingDepthBar.colorFor(one, null);
      expect(def.g, greaterThan(def.r));
    });
  });

  group('磁吸/取整', () {
    test('indexAtPosition:最近档位点 + 0.04s 迟滞', () {
      // 6 槽、宽 300 → s = 50,分界在 50/100/…,迟滞 h = 2。
      expect(ThinkingDepthBar.indexAtPosition(24, 300, 6), 0);
      expect(ThinkingDepthBar.indexAtPosition(30, 300, 6), 0);
      expect(ThinkingDepthBar.indexAtPosition(49, 300, 6), 0);
      expect(ThinkingDepthBar.indexAtPosition(51, 300, 6), 1);
      expect(ThinkingDepthBar.indexAtPosition(275, 300, 6), 5);

      // 从 0 档往右:x=52 不换,53 才换。
      expect(ThinkingDepthBar.indexAtPosition(52, 300, 6, from: 0), 0);
      expect(ThinkingDepthBar.indexAtPosition(53, 300, 6, from: 0), 1);
      // 从 1 档往左:x=48 不换,47 才换。
      expect(ThinkingDepthBar.indexAtPosition(48, 300, 6, from: 1), 1);
      expect(ThinkingDepthBar.indexAtPosition(47, 300, 6, from: 1), 0);
      // 快速跨多档:直接取最近档位。
      expect(ThinkingDepthBar.indexAtPosition(275, 300, 6, from: 0), 5);
      // 越界 clamp 到首尾档。
      expect(ThinkingDepthBar.indexAtPosition(-20, 300, 6, from: 3), 0);
      expect(ThinkingDepthBar.indexAtPosition(400, 300, 6, from: 2), 5);
    });

    test('dragFraction:档位点 ±0.1s 磁吸到中心,±0.6s 外线性', () {
      const w = 300.0;
      const n = 6; // s = 50,R = 20,第 2 档中心 = 125。
      const center = 2.5 * 50;
      expect(
        ThinkingDepthBar.dragFraction(center + 5, w, n),
        closeTo(2.5 / 6, 0.01),
        reason: '+0.1s 落在吸附半径内,绘制位置贴近档位点',
      );
      expect(
        ThinkingDepthBar.dragFraction(center - 5, w, n),
        closeTo(2.5 / 6, 0.01),
      );
      // d = 0.6s = 30 > R → 不磁吸,直接 x/w。
      expect(
        ThinkingDepthBar.dragFraction(center + 30, w, n),
        closeTo(155 / 300, 1e-9),
      );
      expect(
        ThinkingDepthBar.dragFraction(center - 30, w, n),
        closeTo(95 / 300, 1e-9),
      );
      // 磁吸只影响绘制:取整仍是最近档位。
      expect(ThinkingDepthBar.indexAtPosition(center + 30, w, n), 3);
    });

    test('最高档吸附到轨道右端(Max 填满不留缺口)', () {
      const w = 300.0;
      const n = 6; // s = 50,R = 20,最后一档圆点中心 = 275。
      // 距右端 5px(< R)→ 吸附目标改为 width,填充比例 1.0。
      expect(ThinkingDepthBar.dragFraction(295, w, n), closeTo(1.0, 0.01));
      // 最后一档圆点中心距右端 25px > R → 不吸附;松手由静止比例特判
      // 弹到 1.0(动画补偿)。
      expect(
        ThinkingDepthBar.dragFraction(275, w, n),
        closeTo(275 / 300, 1e-9),
      );
    });
  });

  group('渲染', () {
    testWidgets('轨道内没有任何文字', (tester) async {
      await _pump(tester);
      expect(_insideBar(find.byType(Text)), findsNothing);
    });

    testWidgets('渐变色带 painter 生效(不是纯色轨道)', (tester) async {
      await _pump(tester);
      final paints = tester
          .widgetList<CustomPaint>(_insideBar(find.byType(CustomPaint)))
          .where((w) => w.painter != null)
          .toList();
      expect(paints, isNotEmpty);
      expect(paints.first.painter.runtimeType.toString(), contains('TrackPainter'));
    });

    testWidgets('无 efforts 不渲染(0 尺寸、无 painter)', (tester) async {
      await _pump(tester, efforts: const <WorkEffortInfo>[]);
      final size = tester.getSize(find.byType(ThinkingDepthBar));
      expect(size.height, 0, reason: 'SizedBox.shrink 高度为 0');
      expect(_insideBar(find.byType(CustomPaint)), findsNothing);
    });

    testWidgets('默认档显示 Default(chip 同源文案)', (tester) async {
      await _pump(tester);
      expect(ThinkingDepthBar.labelFor(_efforts(), null), 'Default');
      // 初始填充 = 0.5/6,不越界,布局无异常。
      expect(tester.takeException(), isNull);
    });

    testWidgets('Max 档静止填充到 100%', (tester) async {
      await _pump(tester, value: 'max');
      final paints = tester
          .widgetList<CustomPaint>(_insideBar(find.byType(CustomPaint)))
          .where((w) => w.painter != null)
          .toList();
      final fraction = paints.first.painter as dynamic;
      expect(fraction.fraction as double, closeTo(1.0, 1e-9));
    });
  });

  group('切换', () {
    testWidgets('点按按槽位切档,回调收到 effort id', (tester) async {
      final calls = <String?>[];
      await _pump(
        tester,
        onChanged: (effort) async {
          calls.add(effort);
          return null;
        },
      );
      final rect = tester.getRect(find.byType(ThinkingDepthBar));
      // 6 槽,点最右槽中心 → Max。
      await tester.tapAt(
        Offset(rect.left + rect.width * 5.5 / 6, rect.center.dy),
      );
      await tester.pumpAndSettle();
      expect(calls, <String?>['max']);
    });

    testWidgets('拖动过程不请求 host,松手只提交最终档位一次', (tester) async {
      final calls = <String?>[];
      await _pump(
        tester,
        onChanged: (effort) async {
          calls.add(effort);
          return null;
        },
      );
      final rect = tester.getRect(find.byType(ThinkingDepthBar));
      final start = Offset(rect.left + rect.width * 0.1, rect.center.dy);
      final g = await tester.startGesture(start);
      await g.moveBy(const Offset(40, 0));
      await tester.pump();
      await g.moveBy(const Offset(60, 0));
      await tester.pump();
      await g.moveBy(const Offset(80, 0));
      await tester.pump();
      await g.moveBy(const Offset(30, 0));
      await tester.pump();
      expect(calls, isEmpty, reason: '拖动中只更新本地预览,绝不每帧请求 host');

      await g.up();
      await tester.pumpAndSettle();
      expect(calls.length, 1, reason: '一次拖动只发一个请求');
      expect(calls.single, 'xhigh', reason: '松手位置约 80% → 第 4 档(XHigh)');
    });

    testWidgets('拖动越界 clamp 到首尾档', (tester) async {
      final calls = <String?>[];
      await _pump(
        tester,
        value: 'max',
        onChanged: (effort) async {
          calls.add(effort);
          return null;
        },
      );
      final rect = tester.getRect(find.byType(ThinkingDepthBar));
      final g = await tester.startGesture(
        Offset(rect.left + rect.width * 0.8, rect.center.dy),
      );
      await g.moveBy(const Offset(30, 0));
      await tester.pump();
      // 手指移出左边界 → clamp 到 0(Default)。
      await g.moveBy(Offset(-rect.width * 2, 0));
      await tester.pump();
      await g.up();
      await tester.pumpAndSettle();
      expect(calls, <String?>[null]);
    });

    testWidgets('拖动中 onPreviewIndex 实时预览;松手只提交一次并清预览', (tester) async {
      final calls = <String?>[];
      final previews = <int?>[];
      await _pump(
        tester,
        onChanged: (effort) async {
          calls.add(effort);
          return null;
        },
        onPreviewIndex: previews.add,
      );
      final rect = tester.getRect(find.byType(ThinkingDepthBar));
      final g = await tester.startGesture(
        Offset(rect.left + rect.width * 0.1, rect.center.dy),
      );
      await g.moveBy(const Offset(40, 0));
      await tester.pump();
      await g.moveBy(const Offset(20, 0));
      await tester.pump();
      expect(previews, isNotEmpty, reason: '拖动跨档时 chip 已收到预览索引');
      expect(previews.last, isNotNull);
      expect(calls, isEmpty, reason: '预览阶段 onChanged 仍为 0 次');

      await g.moveTo(Offset(rect.left + rect.width * 5.5 / 6, rect.center.dy));
      await tester.pump();
      expect(previews.last, 5, reason: '最右槽中心 → Max 的预览索引');
      expect(calls, isEmpty);

      await g.up();
      await tester.pumpAndSettle();
      expect(calls, <String?>['max'], reason: '松手只提交最终档位一次');
      expect(previews.last, isNull, reason: 'ack 回写后结束预览');
    });
  });
}
