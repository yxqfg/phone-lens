// 探针(临时,任务结束删除):reverse ListView.builder 在"index 0 行增高"时的
// 像素/屏幕位置行为。只依赖 SDK,不依赖 APP 代码。
// 结构照抄 work_screen.dart:2797-2804 —— reverse:true + padding vertical:8。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

String f(double v) => v.toStringAsFixed(1);

/// 状态源:bump() 触发整列表 rebuild(等价 streamingText.value 改值经
/// ValueListenableBuilder 触发的 rebuild)。
class _Host extends StatefulWidget {
  const _Host({required this.idsOf, required this.hOf, required this.padV, required this.onMount, required this.onReady});
  final List<int> Function() idsOf; // builder index → 稳定行 id(照抄 APP 的 ValueKey(it.key))
  final double Function(int id) hOf; // 行 id → 高度
  final double padV;
  final VoidCallback onMount;
  final void Function(VoidCallback bump) onReady;

  @override
  State<_Host> createState() => _HostState();
}

class _HostState extends State<_Host> {
  @override
  void initState() {
    super.initState();
    widget.onReady(() => setState(() {}));
  }

  @override
  Widget build(BuildContext context) {
    final ids = widget.idsOf();
    return ListView.builder(
      reverse: true,
      padding: EdgeInsets.symmetric(horizontal: 10, vertical: widget.padV),
      itemCount: ids.length,
      itemBuilder: (context, i) {
        widget.onMount();
        final id = ids[i];
        return SizedBox(
          key: ValueKey<int>(id),
          height: widget.hOf(id),
          child: Text('id$id', style: const TextStyle(fontSize: 12)),
        );
      },
    );
  }
}

void main() {
  const viewH = 600.0;
  late List<int> ids; // builder index → 行 id;index 0 = 视觉底 = 流式位
  late Map<int, double> h; // 行 id → 高度
  late int mounts; // itemBuilder 调用计数
  late VoidCallback bump;

  void init(List<double> heights, {int firstId = 0}) {
    ids = [for (var i = 0; i < heights.length; i++) firstId + i];
    h = {for (var i = 0; i < heights.length; i++) firstId + i: heights[i]};
  }

  double realMax() => h.values.fold(0.0, (a, b) => a + b) + 16.0 - viewH; // 双侧 padding 8+8

  Widget app({double padV = 8.0}) {
    return MaterialApp(
      home: Align(
        alignment: Alignment.topCenter,
        child: SizedBox(
          height: viewH,
          width: 400,
          child: _Host(
            idsOf: () => ids,
            hOf: (id) => h[id]!,
            padV: padV,
            onMount: () => mounts++,
            onReady: (fn) => bump = fn,
          ),
        ),
      ),
    );
  }

  ScrollPosition pos(WidgetTester t) => t.state<ScrollableState>(find.byType(Scrollable)).position;

  RenderBox vpBox(WidgetTester t) => t.renderObject(find.byType(Viewport)) as RenderBox;

  /// 行 id 盒顶缘相对视口盒顶的 dy;未物化 = null;已挂载未布局 = NaN。
  double? rowDy(WidgetTester t, int id) {
    final fnd = find.byKey(ValueKey<int>(id)).evaluate();
    if (fnd.isEmpty) return null;
    final row = fnd.first.renderObject as RenderBox;
    if (!row.hasSize) return double.nan;
    return row.localToGlobal(Offset.zero).dy - vpBox(t).localToGlobal(Offset.zero).dy;
  }

  /// 只打印"增高前已物化"的行 id 列表(增高后对比同一批行的屏幕位置)。
  String rows(WidgetTester t, List<int> watch) {
    final b = StringBuffer();
    for (final id in watch) {
      final d = rowDy(t, id);
      b.write('i$id=${d == null ? 'GONE' : (d.isNaN ? 'NOSIZE' : f(d))} ');
    }
    return b.toString().trim();
  }

  List<int> materialized(WidgetTester t) =>
      [for (final id in ids) if (find.byKey(ValueKey<int>(id)).evaluate().isNotEmpty) id];

  /// pump 到指定相位,读该相位后的布局结果。
  Future<String> probe(WidgetTester t, EnginePhase phase, String tag, List<int> watch) async {
    final p = pos(t);
    final before = p.pixels;
    final maxB = p.maxScrollExtent;
    final m0 = mounts;
    await t.pump(null, phase);
    return '[$tag] pixels ${f(before)}→${f(p.pixels)} max ${f(maxB)}→${f(p.maxScrollExtent)} '
        'builds=${mounts - m0} | ${rows(t, watch)}';
  }

  Future<void> pumpApp(WidgetTester t, {double padV = 8.0}) async {
    mounts = 0;
    await t.pumpWidget(app(padV: padV));
    await t.pump();
  }

  void emit(List<String> log) {
    for (final l in log) {
      debugPrint('PROBE $l');
    }
  }

  // ───────────────────────────── T0 基线 ─────────────────────────────
  testWidgets('T0 基线:reverse 列表坐标语义', (t) async {
    init(List.filled(10, 100.0));
    await pumpApp(t);
    final log = <String>[];
    log.add(await probe(t, EnginePhase.build, '贴底', [0, 1, 2, 9]));
    log.add('贴底物化=${materialized(t)}');
    pos(t).jumpTo(400);
    log.add(await probe(t, EnginePhase.build, 'jumpTo(400)', [0, 1, 2, 3, 4, 5, 6, 9]));
    log.add('pixels=400 物化=${materialized(t)} 真实max=${f(realMax())}');
    pos(t).jumpTo(416);
    log.add(await probe(t, EnginePhase.build, 'jumpTo(416=真实max)', [0, 1, 4, 5, 6, 7, 8, 9]));
    log.add('最旧端物化=${materialized(t)}');
    emit(log);
  });

  // ───────────────────────────── S1 ─────────────────────────────
  group('S1 非贴底(pixels>0):行 0 增高', () {
    testWidgets('S1-a pixels=400,行0 100→180(+80),行0 在视口外', (t) async {
      init(List.filled(10, 100.0));
      await pumpApp(t);
      pos(t).jumpTo(400);
      await t.pump();
      final watch = materialized(t);
      final log = <String>[
        'pixels=400 物化=$watch',
        await probe(t, EnginePhase.build, 'F0', watch),
      ];
      h[0] = 180;
      bump();
      log.add(await probe(t, EnginePhase.build, 'F1 build后', watch));
      log.add(await probe(t, EnginePhase.layout, 'F1 layout后', watch));
      log.add(await probe(t, EnginePhase.paint, 'F1 paint后', watch));
      log.add(await probe(t, EnginePhase.sendSemanticsUpdate, 'F1 全帧', watch));
      log.add('F1 物化=${materialized(t)} 真实max=${f(realMax())}');
      log.add(await probe(t, EnginePhase.sendSemanticsUpdate, 'F2 全帧(无任何操作)', watch));
      emit(log);
    });

    testWidgets('S1-b pixels=400,行0 100→260(+160),行0 仍在视口外', (t) async {
      init(List.filled(10, 100.0));
      await pumpApp(t);
      pos(t).jumpTo(400);
      await t.pump();
      final watch = materialized(t);
      final log = <String>[
        await probe(t, EnginePhase.build, 'F0', watch),
      ];
      h[0] = 260;
      bump();
      log.add(await probe(t, EnginePhase.layout, 'F1 layout后', watch));
      log.add(await probe(t, EnginePhase.sendSemanticsUpdate, 'F1 全帧', watch));
      log.add('F1 物化=${materialized(t)} 真实max=${f(realMax())}');
      emit(log);
    });

    testWidgets('S1-c 行0 物化在视口内(pixels=150),行0 100→180', (t) async {
      init(List.filled(10, 100.0));
      await pumpApp(t);
      pos(t).jumpTo(150);
      await t.pump();
      final watch = materialized(t);
      final log = <String>[
        await probe(t, EnginePhase.build, 'F0', watch),
      ];
      h[0] = 180;
      bump();
      log.add(await probe(t, EnginePhase.layout, 'F1 layout后', watch));
      log.add(await probe(t, EnginePhase.sendSemanticsUpdate, 'F1 全帧', watch));
      log.add('F1 物化=${materialized(t)}');
      emit(log);
    });

    testWidgets('S1-d pixels=150,行0 100→40(缩矮 60)', (t) async {
      init(List.filled(10, 100.0));
      await pumpApp(t);
      pos(t).jumpTo(150);
      await t.pump();
      final watch = materialized(t);
      final log = <String>[
        await probe(t, EnginePhase.build, 'F0', watch),
      ];
      h[0] = 40;
      bump();
      log.add(await probe(t, EnginePhase.layout, 'F1 layout后', watch));
      log.add(await probe(t, EnginePhase.sendSemanticsUpdate, 'F1 全帧', watch));
      emit(log);
    });

    testWidgets('S1-e 对照:无 padding,pixels=400,行0 100→180', (t) async {
      init(List.filled(10, 100.0));
      await pumpApp(t, padV: 0);
      pos(t).jumpTo(400);
      await t.pump();
      final watch = materialized(t);
      final log = <String>[
        await probe(t, EnginePhase.build, 'F0', watch),
      ];
      h[0] = 180;
      bump();
      log.add(await probe(t, EnginePhase.layout, 'F1 layout后', watch));
      log.add(await probe(t, EnginePhase.sendSemanticsUpdate, 'F1 全帧', watch));
      emit(log);
    });

    testWidgets('S1-f 视口中间的行增高(pixels=400,行 id 5:100→180),对照', (t) async {
      init(List.filled(10, 100.0));
      await pumpApp(t);
      pos(t).jumpTo(400);
      await t.pump();
      final watch = materialized(t);
      final log = <String>[
        await probe(t, EnginePhase.build, 'F0', watch),
      ];
      h[5] = 180;
      bump();
      log.add(await probe(t, EnginePhase.layout, 'F1 layout后', watch));
      log.add(await probe(t, EnginePhase.sendSemanticsUpdate, 'F1 全帧', watch));
      emit(log);
    });
  });

  // ───────────────────────────── S2 ─────────────────────────────
  group('S2 贴底(pixels=0):行 0 增高 / 最新端插入新行', () {
    testWidgets('S2-a pixels=0,行0 100→180', (t) async {
      init(List.filled(10, 100.0));
      await pumpApp(t);
      final watch = materialized(t);
      final log = <String>[
        await probe(t, EnginePhase.build, 'F0', watch),
      ];
      h[0] = 180;
      bump();
      log.add(await probe(t, EnginePhase.layout, 'F1 layout后', watch));
      log.add(await probe(t, EnginePhase.sendSemanticsUpdate, 'F1 全帧', watch));
      emit(log);
    });

    testWidgets('S2-b pixels=0,最新端插入新行 id 100(高 70),旧行 index 全部 +1', (t) async {
      init(List.filled(10, 100.0));
      await pumpApp(t);
      final watch = materialized(t);
      final log = <String>[
        await probe(t, EnginePhase.build, 'F0', watch),
      ];
      ids = [100, ...ids]; // 新行占 index 0,旧行 builder index 全部后移
      h[100] = 70;
      bump();
      log.add(await probe(t, EnginePhase.layout, 'F1 layout后', watch));
      log.add(await probe(t, EnginePhase.sendSemanticsUpdate, 'F1 全帧', watch));
      log.add('i100(新行) dy=${f(rowDy(t, 100)!)}');
      emit(log);
    });

    testWidgets('S2-c pixels=0.0 但 maxScrollExtent 恰为 0(内容刚好填满视口),行0 增高', (t) async {
      // 10 行 × 58.4 = 584 + 16 padding = 600 = 视口高 → max = 0
      init(List.filled(10, 58.4));
      await pumpApp(t);
      final watch = materialized(t);
      final log = <String>[
        'max=${f(pos(t).maxScrollExtent)} 真实max=${f(realMax())}',
        await probe(t, EnginePhase.build, 'F0', watch),
      ];
      h[0] = 138.4;
      bump();
      log.add(await probe(t, EnginePhase.layout, 'F1 layout后', watch));
      log.add(await probe(t, EnginePhase.sendSemanticsUpdate, 'F1 全帧', watch));
      emit(log);
    });
  });
}
