import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../ui/theme_tokens.dart';
import 'work_store.dart';

/// 磁吸参数(全部以槽宽 s = width / slots 为单位,调手感只动这三个常量):
/// - [_kSnapRadius]:吸附半径,离档位点中心 d < R*s 时绘制位置被吸向中心;
/// - [_kSnapExponent]:吸附曲线指数,位移按 (d/R)^k 压缩(越大越"硬",外侧
///   几乎不跟手、靠近中心瞬间粘住);
/// - [_kIndexHysteresis]:换档迟滞,越过档位分界 ±h*s 才换档,避免在边界上
///   手指轻微抖动来回跳档。
const double _kSnapRadius = 0.40;
const double _kSnapExponent = 3.0;
const double _kIndexHysteresis = 0.04;

/// 松手回弹时长(轻微过冲:Curves.easeOutBack,像"弹"到档位点上)。
const Duration _kSnapBackDuration = Duration(milliseconds: 220);

/// 需求6:思考深度档位条(模型卡 header)。
///
/// 设计约束(用户明确要求):
/// - **无滑块**(不要 thumb),一条高 30 / radius 15 的圆角胶囊轨道;
/// - 轨道中央**不画任何文字**——只有胶囊 + 按比例填充 + 等分档位小圆点;
/// - 整条轨道是一条从冷到热的水平色带(低→高:
///   翡翠绿 → 琥珀金 → 橙 → 玫红 → 紫)。轨道底色是同一色带的低透明度版本,
///   填充层裁剪到 `width * fraction` 用全不透明色带,因此档位越高露出的颜色
///   越热,有力量感;
/// - 点按/水平拖动都能切档;拖动过程**实时跟手 + 磁吸 + 本地预览**,
///   松手才提交一次(防抖,绝不每帧请求 host);失败回滚 + 闪 danger + 重震动;
/// - 静止填充边缘与当前档位圆点中心对齐([_restFraction] = (i+0.5)/n),
///   拖动中填充跟手,松手用 easeOutBack 回弹到档位点;
/// - 档位名/档位色通过 [labelFor]/[colorFor]/[indexForValue]/[labelAtIndex]/
///   [colorForIndex] 暴露,会话设置模型卡的 chip 与进度条共用同一套色带与
///   文案;拖动中通过 [onPreviewIndex] 把预览档位实时推给 chip。
///
/// [efforts] 为空时返回 [SizedBox.shrink](由调用方决定是否渲染整块);
/// 第 0 档固定是「Default」(回调传 null),第 i 档是 `efforts[i - 1]`。
class ThinkingDepthBar extends StatefulWidget {
  const ThinkingDepthBar({
    super.key,
    required this.efforts,
    required this.value,
    required this.onChanged,
    this.onPreviewIndex,
  });

  /// host 声明的档位(不含默认档)。`efforts.isEmpty` → 不渲染。
  final List<WorkEffortInfo> efforts;

  /// 当前生效档位 id;null = 默认档(跟随电脑端默认)。
  final String? value;

  /// 切档:参数 null = 默认档。返回 null 表示成功,否则是错误文案。
  final Future<String?> Function(String? effort) onChanged;

  /// 拖动/点按过程中的预览档位(0 = Default);null = 预览结束。
  /// 会话设置弹层据此让模型卡 chip 边拖边变,不必等 host ack 回写。
  final ValueChanged<int?>? onPreviewIndex;

  /// 冷→热色带(低→高):翡翠绿 / 琥珀金 / 橙 / 玫红 / 紫。
  /// 降饱和版:色相不变,只压 S/V,保留力量感但不刺眼。
  static const List<Color> palette = <Color>[
    Color(0xFF3FBF8F),
    Color(0xFFD9A93F),
    Color(0xFFD97A3F),
    Color(0xFFC94A63),
    Color(0xFF8E4FC9),
  ];

  /// 色带停靠点(均匀分布)。
  static const List<double> _stops = <double>[0.0, 0.25, 0.5, 0.75, 1.0];

  /// 水平色带渐变;[opacity] 用于轨道底层的低透明度版本。
  /// 填充层与轨道底层必须是**同一条**渐变,只是透明度不同。
  static LinearGradient gradient({double opacity = 1.0}) => LinearGradient(
    begin: Alignment.centerLeft,
    end: Alignment.centerRight,
    colors: <Color>[for (final c in palette) c.withValues(alpha: opacity)],
    stops: _stops,
  );

  /// 采样色带在归一化位置 [t](0..1) 处的颜色。
  static Color sampleColor(double t) {
    final x = t.clamp(0.0, 1.0);
    for (var i = 1; i < _stops.length; i++) {
      if (x <= _stops[i]) {
        final span = _stops[i] - _stops[i - 1];
        final local = span <= 0 ? 0.0 : (x - _stops[i - 1]) / span;
        return Color.lerp(palette[i - 1], palette[i], local)!;
      }
    }
    return palette.last;
  }

  /// 档位名:Default / 已知短名 / host name / id;目录里找不到的 id 原样显示。
  static String labelFor(List<WorkEffortInfo> efforts, String? value) {
    if (value == null || value.isEmpty) return 'Default';
    final i = efforts.indexWhere((e) => e.id == value);
    return i < 0 ? value : _labelOf(efforts[i]);
  }

  /// 档位值 → 序号(0 = Default,i = `efforts[i - 1]`);未知 id 回落 0。
  /// 拖动预览索引与 chip 共用同一口径。
  static int indexForValue(List<WorkEffortInfo> efforts, String? value) {
    if (value == null || value.isEmpty) return 0;
    final i = efforts.indexWhere((e) => e.id == value);
    return i < 0 ? 0 : i + 1;
  }

  /// 第 [index] 档的固定短名;越界 clamp 到首/尾档。
  static String labelAtIndex(List<WorkEffortInfo> efforts, int index) {
    if (index <= 0 || efforts.isEmpty) return 'Default';
    return _labelOf(efforts[index.clamp(1, efforts.length) - 1]);
  }

  /// 第 [index] 档的代表色(与 [colorFor] 同一色带/压暗规则):按档位序号
  /// 在整条色带上归一化(Default = 绿端,最高档 = 紫端)。
  static Color colorForIndex(
    List<WorkEffortInfo> efforts,
    int index, {
    bool dark = true,
  }) {
    if (efforts.isEmpty) return palette.first;
    final slots = efforts.length + 1;
    final clamped = index.clamp(0, slots - 1);
    final base = sampleColor(clamped / (slots - 1));
    return dark ? base : Color.lerp(base, const Color(0xFF10141A), 0.18)!;
  }

  /// 当前档位的代表色(取自同一条色带):无论模型声明几个档位,最高档恒为
  /// 紫、默认档恒为绿。[dark] = false(浅色主题)时压暗一点,保证 chip 文字
  /// 对比度。
  static Color colorFor(
    List<WorkEffortInfo> efforts,
    String? value, {
    bool dark = true,
  }) => colorForIndex(efforts, indexForValue(efforts, value), dark: dark);

  /// [visibleForTesting] 拖动位置 [x] 经磁吸曲线后的绘制位置(只影响绘制,
  /// 不影响取整/提交):距最近档位点中心 d < R*s 时返回
  /// `c + sign(x-c) * R * (d/R)^k`,否则原样返回。
  static double magneticX(double x, double width, int slots) {
    if (slots <= 0 || width <= 0) return x;
    final s = width / slots;
    final nearest = _nearestIndex(x, width, slots);
    // 最高档特殊处理:吸附目标直接是轨道右端(width),让 Max 松手后填满整条
    // 轨道(其余档位仍吸附到圆点中心)。只在绘制层生效,取整不受影响。
    final center = nearest == slots - 1 ? width : (nearest + 0.5) * s;
    final d = (x - center).abs();
    final r = _kSnapRadius * s;
    if (d >= r) return x;
    final sign = x >= center ? 1.0 : -1.0;
    final t = math.pow(d / r, _kSnapExponent).toDouble();
    return center + sign * r * t;
  }

  /// [visibleForTesting] 拖动中的填充比例(0..1):磁吸后的 x / width。
  static double dragFraction(double x, double width, int slots) {
    if (width <= 0) return 0;
    return (magneticX(x, width, slots) / width).clamp(0.0, 1.0);
  }

  /// [visibleForTesting] 拖动位置 → 档位序号:最近档位点中心取整,并带
  /// 迟滞——从第 [from] 档出发,向右越过 `(from+1)*s+h`、向左越过
  /// `from*s-h` 才换档([from] 为 null 时不做迟滞,点按取整用)。
  static int indexAtPosition(
    double x,
    double width,
    int slots, {
    int? from,
  }) {
    if (slots <= 1 || width <= 0) return 0;
    final nearest = _nearestIndex(x, width, slots);
    if (from == null) return nearest;
    final start = from.clamp(0, slots - 1);
    if (nearest == start) return nearest;
    final s = width / slots;
    final h = _kIndexHysteresis * s;
    if (nearest > start) {
      return x > (start + 1) * s + h ? nearest : start;
    }
    return x < start * s - h ? nearest : start;
  }

  /// 最近档位点中心的下标(无迟滞)。
  static int _nearestIndex(double x, double width, int slots) =>
      ((x / (width / slots)) - 0.5).round().clamp(0, slots - 1);

  /// 文案:已知 id 走固定短名,其余优先 host 的 name,最后 id。
  static String _labelOf(WorkEffortInfo e) {
    const known = <String, String>{
      'off': 'Off',
      'minimal': 'Minimal',
      'low': 'Low',
      'medium': 'Medium',
      'high': 'High',
      'xhigh': 'XHigh',
      'max': 'Max',
      'ultra': 'Ultra',
    };
    final fixed = known[e.id.toLowerCase()];
    if (fixed != null) return fixed;
    final name = e.name?.trim() ?? '';
    return name.isNotEmpty ? name : e.id;
  }

  @override
  State<ThinkingDepthBar> createState() => _ThinkingDepthBarState();
}

class _ThinkingDepthBarState extends State<ThinkingDepthBar> {
  /// 当前显示档位(0 = Default)。拖动时是预览值。
  int _index = 0;

  /// 最近一次确认生效的档位(失败回滚目标 / 松手提交比较基准)。
  int _committed = 0;

  /// 请求在飞:挡连点/拖动。
  bool _busy = false;

  /// 正在水平拖动:此期间只更新本地预览,不请求 host。
  bool _dragging = false;

  /// 拖动中的手指横坐标(本地坐标);null = 非拖动。每帧更新让填充跟手,
  /// 绘制前经磁吸曲线吸附到档位点。
  double? _dragX;

  /// 失败闪红(danger 填充约 600ms 后回到正常配色)。
  bool _flashError = false;

  @override
  void initState() {
    super.initState();
    _committed = _indexFor(widget.value);
    _index = _committed;
  }

  @override
  void didUpdateWidget(ThinkingDepthBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 外部值变化(切模型 / host 广播)时同步;请求在飞/拖动期间以本地值为准,
    // 避免旧值回灌把用户刚选的档位弹回去。
    if (!_busy && !_dragging && oldWidget.value != widget.value) {
      final next = _indexFor(widget.value);
      _committed = next;
      _index = next;
      // 权威值落地 = 本次交互的 ack 已回写,结束 chip 预览。放到帧后通知,
      // 避免 build 期间回写 ValueNotifier 触发 markNeedsBuild。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) widget.onPreviewIndex?.call(null);
      });
    }
  }

  int get _slots => widget.efforts.length + 1;

  int _indexFor(String? effort) =>
      ThinkingDepthBar.indexForValue(widget.efforts, effort);

  /// 第 index 档对应的 effort id;0 档 = null(默认档,**绝不能传 'default'
  /// 或空串**,dsh 会拒绝)。
  String? _effortAt(int index) =>
      index <= 0 ? null : widget.efforts[index - 1].id;

  String _labelAt(int index) {
    if (index <= 0) return 'Default';
    return ThinkingDepthBar._labelOf(widget.efforts[index - 1]);
  }

  /// 静止时的填充比例:填充边缘与当前档位圆点中心对齐(第 i 档中心 =
  /// (i+0.5)/n)——Default 只到半格。**最高档特判填满 1.0**:用户要求
  /// Max 不能留缺口;松手动画(easeOutBack)会从吸附位置自然吸到最右端。
  double _restFraction(int index) {
    final n = _slots;
    if (n <= 0) return 0;
    if (index == n - 1) return 1.0;
    return (index + 0.5) / n;
  }

  /// 拖动/点按位置 → 档位序号(带迟滞,防边界抖动)。
  int _indexAt(double dx, double width) => ThinkingDepthBar.indexAtPosition(
    dx,
    width,
    _slots,
    from: _index,
  );

  void _selectAt(double dx, double width) {
    if (_busy || width <= 0) return;
    _selectIndex(_indexAt(dx, width));
  }

  /// 点按/语义增减:预览 + 立即提交。
  void _selectIndex(int index) {
    if (_busy || (index == _committed && index == _index)) return;
    setState(() => _index = index);
    widget.onPreviewIndex?.call(index);
    _commit(index);
  }

  /// 拖动开始/更新:每帧记录手指位置(填充跟手)并更新预览档位;
  /// 全程不发请求。跨档时轻微触感 + 通知 chip。
  void _previewAt(double dx, double width) {
    if (_busy || width <= 0) return;
    final index = _indexAt(dx, width);
    final changed = index != _index;
    setState(() {
      _dragX = dx;
      if (changed) _index = index;
    });
    if (changed) {
      HapticFeedback.selectionClick();
      widget.onPreviewIndex?.call(index);
    }
  }

  /// 松手:预览档位与已确认档位不同才提交一次(一次拖动最多一个请求)。
  void _endDrag() {
    final index = _index;
    setState(() {
      _dragging = false;
      _dragX = null;
    });
    if (_busy) return;
    if (index == _committed) {
      // 拖动期间外部值可能被 host 广播更新(didUpdateWidget 跳过了同步),
      // 没提交时补一次同步,避免界面停在旧值。
      final external = _indexFor(widget.value);
      if (external != _committed) {
        setState(() {
          _committed = external;
          _index = external;
        });
      }
      // 回到原档:预览结束,chip 回落到权威值。
      widget.onPreviewIndex?.call(null);
      return;
    }
    _commit(index);
  }

  /// 拖动被取消(系统手势抢占等):回到 host 当前权威档位并清预览。
  void _cancelDrag() {
    if (_busy) return;
    final external = _indexFor(widget.value);
    setState(() {
      _dragging = false;
      _dragX = null;
      _committed = external;
      _index = external;
    });
    widget.onPreviewIndex?.call(null);
  }

  Future<void> _commit(int index) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _index = index;
    });
    final err = await widget.onChanged(_effortAt(index));
    if (!mounted) return;
    if (err == null) {
      HapticFeedback.lightImpact();
      // ack 已回写权威值 → 预览使命结束;尚未回写则保留预览,等
      // didUpdateWidget 收到新值时再清(避免 chip 闪回旧值一帧)。
      final settled = _indexFor(widget.value) == index;
      setState(() {
        _busy = false;
        _committed = index;
        _index = index;
      });
      if (settled) widget.onPreviewIndex?.call(null);
      return;
    }
    // 失败:回滚到 host 当前权威值 + 闪红 + 重震动(用户能立刻感到"没切成功")。
    HapticFeedback.heavyImpact();
    final external = _indexFor(widget.value);
    setState(() {
      _busy = false;
      _committed = external;
      _index = external;
      _flashError = true;
    });
    widget.onPreviewIndex?.call(null);
    Future<void>.delayed(const Duration(milliseconds: 600), () {
      if (mounted) setState(() => _flashError = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    if (widget.efforts.isEmpty) return const SizedBox.shrink();
    final c = PLColors.of(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final n = _slots;
    final canInc = _index < n - 1;
    final canDec = _index > 0;

    return Semantics(
      label: '思考深度',
      value: _labelAt(_index),
      increasedValue: canInc ? _labelAt(_index + 1) : null,
      decreasedValue: canDec ? _labelAt(_index - 1) : null,
      onIncrease: canInc ? () => _selectIndex(_index + 1) : null,
      onDecrease: canDec ? () => _selectIndex(_index - 1) : null,
      child: SizedBox(
        height: 44, // 44dp 透明命中区(视觉轨道只有 30)
        width: double.infinity,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final width = constraints.maxWidth;
            // 拖动中:填充边缘严格跟手(经磁吸曲线);静止:对齐档位点中心。
            final fraction = _dragging && _dragX != null
                ? ThinkingDepthBar.dragFraction(_dragX!, width, n)
                : _restFraction(_index);
            return GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTapUp: _busy
                  ? null
                  : (d) => _selectAt(d.localPosition.dx, width),
              onHorizontalDragStart: _busy
                  ? null
                  : (d) {
                      setState(() => _dragging = true);
                      _previewAt(d.localPosition.dx, width);
                    },
              onHorizontalDragUpdate: _busy || !_dragging
                  ? null
                  : (d) => _previewAt(d.localPosition.dx, width),
              onHorizontalDragEnd: _busy || !_dragging
                  ? null
                  : (_) => _endDrag(),
              onHorizontalDragCancel: _busy ? null : _cancelDrag,
              child: Center(
                child: SizedBox(
                  height: 30,
                  width: double.infinity,
                  child: TweenAnimationBuilder<double>(
                    // 首帧 begin == end:不从 0 生长,直接以当前档位呈现。
                    // 拖动期间 duration 归零,填充实时跟手;松手/点按回到
                    // 220ms easeOutBack,轻微过冲 = "弹"到档位点上。
                    tween: Tween<double>(begin: fraction, end: fraction),
                    duration: _dragging
                        ? Duration.zero
                        : _kSnapBackDuration,
                    curve: _dragging ? Curves.linear : Curves.easeOutBack,
                    builder: (context, animated, _) {
                      return CustomPaint(
                        painter: _TrackPainter(
                          fraction: animated.clamp(0.0, 1.0),
                          current: _index,
                          slots: n,
                          track: c.divider,
                          surface: c.containerBg,
                          dark: isDark,
                          flashError: _flashError,
                          flashColor: c.danger,
                        ),
                      );
                    },
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}

/// 对比色:填充/色带亮度 ≥ 0.21 用近黑,否则用白。
///
/// 阈值 0.21 是实测得出的分界:旧实现用
/// `ThemeData.estimateBrightnessForColor` 在琥珀金/橙段会把"偏亮的橙"判成
/// 亮色而取白,白点在橙底上对比不足;0.21 阈值让橙段稳定取近黑。
Color _onColor(Color bg) =>
    bg.computeLuminance() >= 0.21 ? const Color(0xFF10141A) : Colors.white;

/// 轨道绘制:胶囊底(divider + 低透明度色带)+ 按比例的全不透明色带填充
/// + 等分槽位上的档位圆点(当前档放大)。圆点画在填充之后。
class _TrackPainter extends CustomPainter {
  const _TrackPainter({
    required this.fraction,
    required this.current,
    required this.slots,
    required this.track,
    required this.surface,
    required this.dark,
    required this.flashError,
    required this.flashColor,
  });

  final double fraction;
  final int current;
  final int slots;
  final Color track;

  /// 弹层底色:当前档圆点外圈的光晕色,把"半月"与填充边缘隔开。
  final Color surface;
  final bool dark;
  final bool flashError;
  final Color flashColor;

  @override
  void paint(Canvas canvas, Size size) {
    final radius = Radius.circular(size.height / 2);
    final pill = RRect.fromRectAndRadius(Offset.zero & size, radius);
    final rect = Offset.zero & size;

    // 底色:先铺 divider 保证对比,再叠低透明度完整色带(让用户看到整条色带)。
    canvas.drawRRect(pill, Paint()..color = track);
    canvas.drawRRect(
      pill,
      Paint()
        ..shader = ThinkingDepthBar.gradient(
          opacity: dark ? 0.18 : 0.20,
        ).createShader(rect),
    );

    // 填充层:裁剪到 width * fraction 的全不透明色带;失败时闪 danger。
    final cut = size.width * fraction;
    if (fraction > 0) {
      canvas.save();
      canvas.clipRRect(pill);
      final fillRect = Rect.fromLTWH(0, 0, cut, size.height);
      final fillPaint = Paint();
      if (flashError) {
        fillPaint.color = flashColor;
      } else {
        fillPaint.shader = ThinkingDepthBar.gradient().createShader(rect);
      }
      canvas.drawRect(fillRect, fillPaint);
      canvas.restore();
    }

    // 档位圆点:直径 4.5,等分槽位中心;当前档放大到 6。
    // 当前档的填充边缘恰好落在圆点中心(半月),先画一圈 surface 光晕把
    // 填充边缘隔开,再画按填充亮度取反的核心点。
    for (var i = 0; i < slots; i++) {
      final x = (i + 0.5) * size.width / slots;
      final pos = Offset(x, size.height / 2);
      if (i == current) {
        canvas.drawCircle(pos, 4.6, Paint()..color = surface);
        final fillColor = ThinkingDepthBar.sampleColor(
          size.width <= 0 ? 0 : x / size.width,
        );
        canvas.drawCircle(pos, 3.0, Paint()..color = _onColor(fillColor));
        continue;
      }
      final onFill = x <= cut;
      final color = onFill
          ? _onColor(
              ThinkingDepthBar.sampleColor(x / size.width),
            ).withValues(alpha: 0.55)
          : (dark
                ? Colors.white.withValues(alpha: 0.50)
                : const Color(0xFF10141A).withValues(alpha: 0.35));
      canvas.drawCircle(pos, 2.25, Paint()..color = color);
    }
  }

  @override
  bool shouldRepaint(_TrackPainter old) =>
      old.fraction != fraction ||
      old.current != current ||
      old.slots != slots ||
      old.track != track ||
      old.surface != surface ||
      old.dark != dark ||
      old.flashError != flashError ||
      old.flashColor != flashColor;
}
