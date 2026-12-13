import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';

/// 性能实测专用（2026-12-12）：用 `--dart-define=PERF_LOG=true` 构建时，把
/// 每秒的帧统计打成一行 logcat（tag = flutter，前缀 `PERFLOG`），供 adb
/// 侧对比「磨砂开 / 关」在真机上的帧耗时与掉帧数。
///
/// 正式包不带这个 define：`enabled` 是编译期常量，整段代码被 tree-shake，
/// 零开销。所以测量用的是 release 构建（与用户手上的包同一渲染路径），
/// 而不是 profile 构建。
///
/// 口径：
/// - `b` / `bx`：UI 线程（build + layout + paint）平均 / 最大耗时 ms；
/// - `r` / `rx`：光栅线程平均 / 最大耗时 ms——背景模糊（BackdropFilter）
///   的代价落在这里；
/// - `g`：连续渲染中相邻帧 vsync 间隔的中位数 ms（≈ 刷新周期）；
/// - `gx`：连续渲染中最大的帧间隔 ms（卡顿一次有多久）；
/// - `drop` / `lost`：帧间隔超过 1.6 个周期的次数 / 因此丢掉的帧数
///   （`Σ(gap / 周期 − 1)`）。空闲时不出帧，间隔 ≥ 250ms 的不计入。
class PerfLog {
  static const bool enabled = bool.fromEnvironment('PERF_LOG');

  static void install() {
    if (!enabled) return;
    _Collector().bind();
  }
}

class _Collector {
  final _sw = Stopwatch()..start();

  double _lastVsyncUs = double.nan;
  int _n = 0;
  double _buildSum = 0, _buildMax = 0;
  double _rasterSum = 0, _rasterMax = 0;
  final List<double> _gaps = [];

  void bind() {
    SchedulerBinding.instance.addTimingsCallback(_onTimings);
    Timer.periodic(const Duration(seconds: 1), (_) => _flush());
    final views = ui.PlatformDispatcher.instance.views;
    final rate = views.isEmpty ? 0.0 : views.first.display.refreshRate;
    final size =
        views.isEmpty ? 'n/a' : '${views.first.physicalSize}';
    debugPrint('PERFLOG START rate=$rate physical=$size');
  }

  void _onTimings(List<FrameTiming> timings) {
    for (final t in timings) {
      final vsync = t.timestampInMicroseconds(ui.FramePhase.vsyncStart);
      final build = t.buildDuration.inMicroseconds / 1000.0;
      final raster = t.rasterDuration.inMicroseconds / 1000.0;
      _n++;
      _buildSum += build;
      if (build > _buildMax) _buildMax = build;
      _rasterSum += raster;
      if (raster > _rasterMax) _rasterMax = raster;
      if (!_lastVsyncUs.isNaN) {
        final gap = (vsync - _lastVsyncUs) / 1000.0;
        // 只统计连续渲染中的帧；两次操作之间的空闲间隙不算掉帧。
        if (gap > 0 && gap < 250) _gaps.add(gap);
      }
      _lastVsyncUs = vsync.toDouble();
    }
  }

  void _flush() {
    if (_n == 0) {
      debugPrint('PERFLOG {"t":${_sw.elapsedMilliseconds},"n":0}');
      return;
    }
    _gaps.sort();
    final n = _gaps.length;
    // 基准周期：取活跃帧间隔里 10% 分位——满帧时它就是刷新周期，
    // 比全局最小值抗噪。
    final base = n == 0
        ? double.nan
        : _gaps[(n * 0.10).floor().clamp(0, n - 1)];
    double gapMax = 0;
    var drop = 0;
    var lost = 0.0;
    if (n > 0) {
      for (final g in _gaps) {
        if (g > gapMax) gapMax = g;
        if (g > base * 1.6) {
          drop++;
          lost += g / base - 1;
        }
      }
    }
    debugPrint('PERFLOG {'
        '"t":${_sw.elapsedMilliseconds},'
        '"n":$_n,'
        '"b":${(_buildSum / _n).toStringAsFixed(2)},'
        '"bx":${_buildMax.toStringAsFixed(2)},'
        '"r":${(_rasterSum / _n).toStringAsFixed(2)},'
        '"rx":${_rasterMax.toStringAsFixed(2)},'
        '"g":${n == 0 ? double.nan : _gaps[n ~/ 2].toStringAsFixed(2)},'
        '"base":${base.isNaN ? double.nan : base.toStringAsFixed(2)},'
        '"gx":${gapMax.toStringAsFixed(1)},'
        '"drop":$drop,'
        '"lost":${lost.toStringAsFixed(1)}'
        '}');
    _n = 0;
    _buildSum = 0;
    _buildMax = 0;
    _rasterSum = 0;
    _rasterMax = 0;
    _gaps.clear();
  }
}
