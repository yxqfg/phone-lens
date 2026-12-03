import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:image/image.dart' as img;

/// A small, fully-usable crop screen replacing image_cropper (whose UCrop
/// backend lost rotation control and lets the crop frame overshoot/zoom).
///
/// - Rotation via a 90° button (0/90/180/270), never free two-finger.
/// - Crop frame snapped strictly inside the image — cannot exceed or trigger
///   the "auto-zoom" UCrop quirk.
/// - Annotation strokes: freehand 画笔 (opaque marker) and 马赛克 (pixelate
///   blocks), drawn on the full image before the crop — whatever the crop
///   frame excludes is naturally discarded at export.
/// - Back / cancel discards the photo (returns null).
class CropScreen extends StatefulWidget {
  final Uint8List bytes;
  /// Default crop frame = a centered box of this fraction of the image
  /// (1.0 = the whole image). 1.2.3 起默认 100%：手柄改用向内延伸的
  /// L 形角标 + 更宽的命中半径，贴边也能拖。
  final double defaultCropRatio;
  /// Batch mode: the full ordered set of gallery images to crop one-by-one.
  /// When set, the screen keeps a single continuous session — after each crop
  /// it uploads (with a blocking "上传中…" overlay) then loads the next image
  /// in-place, never bouncing back to the viewfinder. The top-right button
  /// reads "下一张" until the last image, which reads "完成". The ✕ discards
  /// ALL remaining images and returns to the viewfinder.
  final List<Uint8List>? batch;
  /// Upload filenames, parallel to [batch]. Optional.
  final List<String>? batchNames;
  /// Uploads one cropped result. Only used in batch mode.
  final Future<void> Function(Uint8List bytes, String name)? onBatchUpload;
  const CropScreen({
    super.key,
    required this.bytes,
    this.defaultCropRatio = 1.0,
    this.batch,
    this.batchNames,
    this.onBatchUpload,
  });

  @override
  State<CropScreen> createState() => _CropScreenState();
}

enum _DrawMode { crop, pen, mosaic }

/// One freehand stroke in IMAGE pixel coordinates. Points arrive quantized
/// ([_BakeStroke] doubles) so the exporter in a background isolate never sees
/// dart:ui types.
class _Stroke {
  _Stroke({
    required this.mosaic,
    required this.points,
    required this.width,
    this.colorRgb = _defaultPenRgb,
    required this.createdMs,
  });
  final bool mosaic;
  final List<Offset> points;
  /// Pen: line thickness in image px. Mosaic: block size in image px (the
  /// painted band is ~2.2 blocks wide so one pass covers what it crosses).
  final double width;
  /// Pen only: 0xRRGGBB of the marker color (mosaic ignores it).
  final int colorRgb;
  /// Epoch ms at creation — lets the pinch sweep recognise stray tap-dots.
  final int createdMs;

  _BakeStroke toBake() => _BakeStroke(
        mosaic: mosaic,
        xs: [for (final p in points) p.dx],
        ys: [for (final p in points) p.dy],
        width: width,
        r: (colorRgb >> 16) & 0xFF,
        g: (colorRgb >> 8) & 0xFF,
        b: colorRgb & 0xFF,
      );
}

const int _defaultPenRgb = 0xE5484D; // the classic marker red

/// 1.2.3: 手柄尺寸不再可配（设置项已删除），固定为视觉 14px。
/// 视觉尺寸与命中范围解耦：角标画成向内延伸的 L 形，触控半径另算
/// [_kCropHandleGrab] 屏幕像素 —— 100% 全画幅时角落在图像边缘，
/// 仍有一段朝画面内部的宽命中带，手指不必压到屏幕边缘（系统手势区）。
const double _kCropHandleVisual = 14;
const double _kCropHandleGrab = 48;

/// Plain-data stroke for the background isolate (no dart:ui dependencies).
class _BakeStroke {
  _BakeStroke({
    required this.mosaic,
    required this.xs,
    required this.ys,
    required this.width,
    this.r = 0xE5,
    this.g = 0x48,
    this.b = 0x4D,
  });
  final bool mosaic;
  final List<double> xs;
  final List<double> ys;
  final double width;
  final int r, g, b;
}

class _BakeArgs {
  _BakeArgs({required this.image, required this.strokes});
  final img.Image image;
  final List<_BakeStroke> strokes;
}

/// Round-capped coverage outline of a thick polyline — union of rounded
/// segments. Used ONLY for mosaic (a blocky aesthetic hides the joints); the
/// pen paints a smooth stroked centerline instead (see _polylinePath).
Path _strokeOutline(List<Offset> pts, double width) {
  final path = Path();
  if (pts.isEmpty) return path;
  final r = width / 2;
  if (pts.length == 1) {
    path.addOval(Rect.fromCircle(center: pts.first, radius: r));
    return path;
  }
  for (var i = 0; i < pts.length - 1; i++) {
    final rect = Rect.fromPoints(pts[i], pts[i + 1]);
    path.addRRect(RRect.fromRectAndRadius(rect.inflate(r), Radius.circular(r)));
  }
  return path;
}

/// Centerline of a polyline — painted with a round-cap/round-join stroke, so
/// the pen reads as one smooth continuous marker line (the old per-segment
/// rounded-rect union looked like chained boxes at every joint).
Path _polylinePath(List<Offset> pts) {
  final path = Path();
  if (pts.isEmpty) return path;
  path.moveTo(pts.first.dx, pts.first.dy);
  for (var i = 1; i < pts.length; i++) {
    path.lineTo(pts[i].dx, pts[i].dy);
  }
  return path;
}

/// Background-isolate bake: draw every stroke into the decoded image with the
/// `image` package, so the exported JPEG matches what the preview showed.
img.Image _bakeStrokes(_BakeArgs args) {
  final image = args.image;
  for (final s in args.strokes) {
    if (s.mosaic) {
      _bakeMosaic(image, s);
    } else {
      _bakePen(image, s);
    }
  }
  return image;
}

void _bakePen(img.Image image, _BakeStroke s) {
  final color = image.getColor(s.r, s.g, s.b);
  final thickness = s.width.round().clamp(1, 512);
  final radius = (s.width / 2).round();
  // a filled circle at EVERY point + line segments between: the circles mask
  // the square joints drawLine would otherwise leave at each turn, matching
  // the round-cap preview
  for (var i = 0; i < s.xs.length; i++) {
    final x = s.xs[i].round();
    final y = s.ys[i].round();
    img.fillCircle(image, x: x, y: y, radius: radius, color: color);
    if (i > 0) {
      img.drawLine(
        image,
        x1: s.xs[i - 1].round(),
        y1: s.ys[i - 1].round(),
        x2: x,
        y2: y,
        color: color,
        thickness: thickness,
      );
    }
  }
}

void _bakeMosaic(img.Image image, _BakeStroke s) {
  final cell = s.width.round().clamp(4, 512);
  // walk the polyline, averaging the grid cell under every sample point
  final seen = <String>{};
  void touch(double fx, double fy) {
    final gx = (fx.round() ~/ cell) * cell;
    final gy = (fy.round() ~/ cell) * cell;
    final key = '$gx:$gy';
    if (!seen.add(key)) return;
    _fillMosaicBlock(image, gx, gy, cell);
  }

  for (var i = 0; i < s.xs.length - 1; i++) {
    final x0 = s.xs[i], y0 = s.ys[i], x1 = s.xs[i + 1], y1 = s.ys[i + 1];
    final len = math.sqrt((x1 - x0) * (x1 - x0) + (y1 - y0) * (y1 - y0));
    final steps = (len / (cell / 2)).ceil().clamp(1, 8192);
    for (var k = 0; k <= steps; k++) {
      final t = k / steps;
      touch(x0 + (x1 - x0) * t, y0 + (y1 - y0) * t);
    }
  }
  if (s.xs.length == 1) touch(s.xs.first, s.ys.first);
}

void _fillMosaicBlock(img.Image image, int gx, int gy, int cell) {
  final xStart = gx.clamp(0, image.width);
  final yStart = gy.clamp(0, image.height);
  final xEnd = (gx + cell).clamp(0, image.width);
  final yEnd = (gy + cell).clamp(0, image.height);
  if (xEnd <= xStart || yEnd <= yStart) return;
  int r = 0, g = 0, b = 0, n = 0;
  for (var y = yStart; y < yEnd; y += 2) {
    for (var x = xStart; x < xEnd; x += 2) {
      final p = image.getPixel(x, y);
      r += p.r.toInt();
      g += p.g.toInt();
      b += p.b.toInt();
      n++;
    }
  }
  if (n == 0) return;
  final avg = image.getColor(r ~/ n, g ~/ n, b ~/ n);
  for (var y = yStart; y < yEnd; y++) {
    for (var x = xStart; x < xEnd; x++) {
      image.setPixel(x, y, avg);
    }
  }
}

class _CropScreenState extends State<CropScreen> {
  img.Image? _image;
  Rect? _crop; // in IMAGE pixel coordinates
  Uint8List? _displayBytes; // encoded current view (rotation applied)
  bool _loading = true;
  String? _error;
  // gesture mode
  static const _none = 0, _move = 1, _tl = 2, _tr = 3, _bl = 4, _br = 5;
  int _mode = _none;
  double _imgW = 0, _imgH = 0;
  // batch session state
  bool _uploading = false;
  int _uploaded = 0;
  // ── strokes ──────────────────────────────────────────────────────────────
  _DrawMode _drawMode = _DrawMode.crop;
  final List<_Stroke> _strokes = [];
  // Pen width / mosaic block size as a fraction of image width — the
  // secondary toolbar sliders map continuously onto these ranges. Defaults
  // match the old middle tiers (0.03 pen / 0.04 mosaic).
  static const _penFracMin = 0.004, _penFracMax = 0.08;
  static const _mosaicFracMin = 0.01, _mosaicFracMax = 0.12;
  double _penFrac = 0.03;
  double _mosaicFrac = 0.04;
  int _penColorIdx = 0;
  /// Secondary toolbar visibility: tapping the already-active mode button in
  /// the main bar toggles this (so the size/color panel stops covering the
  /// image while drawing). Picking a new mode always opens it again.
  bool _settingsOpen = true;
  static const _penColors = [
    Color(0xFFE5484D), // red
    Color(0xFF0090FF), // blue
    Color(0xFFFFC53D), // amber
    Color(0xFF46A758), // green
    Color(0xFF17181C), // black
    Color(0xFFF5F5F5), // white
  ];
  ui.Image? _pixelated; // pixelated WHOLE image, for the mosaic preview layer
  bool _pixelating = false;
  /// Generation counter: every discard/rotate/load bumps it; a build whose
  /// captured gen is stale disposes its result instead of installing it (the
  /// old code let a slow older-tier build overwrite a newer one, or attach a
  /// layer built from the pre-rotation image).
  int _pixelGen = 0;

  // ── zoom (fine editing) ──────────────────────────────────────────────────
  // Pinch-zoom pans the WHOLE canvas (image + strokes + crop frame together);
  // every stroke is stored in image space, so zoom never touches stroke data.
  static const _zoomMin = 1.0, _zoomMax = 6.0;
  double _zoom = 1.0;
  Offset _pan = Offset.zero; // screen-space translation at the current zoom
  // gesture bookkeeping: per-gesture pinch flag (a second finger must never
  // morph into a stray pen stroke / crop drag when it lifts), and the zoom
  // gesture's start values for focal-anchored scaling
  bool _pinchedThisGesture = false;
  /// Edge-trigger flag: the stray-dot sweep for the in-progress pinch has
  /// already run (start + update callbacks of the same gesture must not
  /// re-run it).
  bool _pinchStraySwept = false;
  /// A stroke younger than this and still a single untouched point is treated
  /// as the stray tap-dot a pinch finger leaves behind (finger lands → stroke
  /// created → next finger lands a moment later → zoom starts). Deliberate
  /// tap-dots are older than any realistic tap→pinch switch and survive.
  static const _strayDotWindowMs = 600;
  double _zoomBase = 1.0;
  Offset _panBase = Offset.zero;
  Offset _focalStart = Offset.zero;
  bool get _zoomed => _zoom > 1.001;

  double get _penWidth => (_imgW * _penFrac).clamp(8.0, 512.0);
  double get _mosaicCell => (_imgW * _mosaicFrac).clamp(8.0, 512.0);

  bool get _isBatch => widget.batch != null && widget.batch!.isNotEmpty;
  int _currentIndex = 0;
  bool get _hasNext => _isBatch && _currentIndex < widget.batch!.length - 1;
  Uint8List get _currentBytes => _isBatch ? widget.batch![_currentIndex] : widget.bytes;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _pixelated?.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      var decoded = img.decodeImage(_currentBytes);
      if (decoded == null) throw StateError("无法解码图片");
      // apply EXIF orientation so what we show == what we crop
      decoded = img.bakeOrientation(decoded);
      _image = decoded;
      _imgW = decoded.width.toDouble();
      _imgH = decoded.height.toDouble();
      _crop = _centeredCrop(_imgW, _imgH, widget.defaultCropRatio);
      _displayBytes = _encode(decoded);
      _strokes.clear();
      _drawMode = _DrawMode.crop; // fresh image: back to crop mode (batch flow)
      _settingsOpen = true;
      _resetZoom();
      _discardPixelated();
      if (mounted) setState(() => _loading = false);
      // entering mosaic mode later builds it lazily; nothing eager here
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = '加载图片失败: $e';
          _loading = false;
        });
      }
    }
  }

  Uint8List _encode(img.Image im) => Uint8List.fromList(img.encodeJpg(im, quality: 92));

  Rect _centeredCrop(double w, double h, double ratio) {
    final r = ratio.clamp(0.2, 1.0);
    return Rect.fromLTWH((w * (1 - r)) / 2, (h * (1 - r)) / 2, w * r, h * r);
  }

  Future<void> _rotate90() async {
    if (_image == null) return;
    // stroke coordinates are image-space; rotation remaps every point and
    // cannot be preserved — warn before wiping visible user work
    if (_strokes.isNotEmpty) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('清除标注并旋转?'),
          content: const Text('画笔和马赛克无法随旋转保留,旋转后将全部清除。'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('旋转')),
          ],
        ),
      );
      if (ok != true || !mounted) return;
    }
    final rotated = img.copyRotate(_image!, angle: 90);
    setState(() {
      _image = rotated;
      _imgW = rotated.width.toDouble();
      _imgH = rotated.height.toDouble();
      _crop = _centeredCrop(_imgW, _imgH, widget.defaultCropRatio); // centered box of the new frame
      _displayBytes = _encode(rotated);
      // stroke coordinates are image-space; rotation remaps every point, so
      // the honest (and simplest) behaviour is to start clean
      _strokes.clear();
      _resetZoom(); // new frame geometry — a stale zoom would mis-clamp
      _discardPixelated();
    });
  }

  void _setDrawMode(_DrawMode m) {
    setState(() {
      _drawMode = m;
      if (m != _DrawMode.crop) _settingsOpen = true;
    });
    if (m == _DrawMode.mosaic) _ensurePixelated();
  }

  /// Tapping the already-active pen/mosaic button in the main bar toggles the
  /// secondary toolbar (crop has no secondary toolbar — tapping it just
  /// switches back).
  void _toggleSettings() => setState(() => _settingsOpen = !_settingsOpen);

  void _setPenFrac(double v) => setState(() => _penFrac = v);

  /// Slider drag: [onChanged] updates the fraction only; [onChangeEnd] also
  /// rebuilds the pixelated mosaic layer (expensive — never run per-frame).
  void _setMosaicFrac(double v, {required bool commit}) {
    setState(() => _mosaicFrac = v);
    if (commit) {
      _discardPixelated();
      _ensurePixelated();
    }
  }

  void _setPenColor(int i) => setState(() => _penColorIdx = i);

  /// Sweep away every single-point stroke younger than [_strayDotWindowMs] —
  /// the tap-dot EACH pinch finger can leave before the zoom kicks in.
  /// Time-window based on purpose: Flutter may tear a pinch down into
  /// end→start reconfigurations as fingers land, so per-gesture tracking
  /// misses fingers; a fresh untouched dot can only be pinch debris (a
  /// deliberate dot always predates the pinch by a clear margin).
  void _cancelPinchStrayDots() {
    final now = DateTime.now().millisecondsSinceEpoch;
    final strays = <_Stroke>[
      for (final s in _strokes)
        if (s.points.length == 1 && now - s.createdMs < _strayDotWindowMs) s,
    ];
    if (strays.isEmpty) return;
    setState(() {
      for (final s in strays) {
        _strokes.remove(s);
      }
    });
  }

  // ── zoom helpers ─────────────────────────────────────────────────────────
  void _resetZoom() {
    _zoom = 1.0;
    _pan = Offset.zero;
    _pinchedThisGesture = false;
  }

  /// Screen-space → content-space (the un-transformed canvas the image,
  /// strokes and crop frame live in). Pan/zoom only ever change the VIEW.
  Offset _toContent(Offset screen) => (screen - _pan) / _zoom;

  /// Apply a zoom/pan from the pinch gesture, clamped so the image can never
  /// leave the viewport: each axis with enough content pins its edges to the
  /// viewport, a smaller axis stays centred. [imgRect] is the fit-contain
  /// rectangle in content space, [viewport] the LayoutBuilder size.
  void _applyZoomPan(double zoom, Offset pan, Rect imgRect, Size viewport) {
    final z = zoom.clamp(_zoomMin, _zoomMax);
    if (z <= 1.001) {
      // fully zoomed out == the initial fit view; kill any residual pan
      if (_zoom != 1.0 || _pan != Offset.zero) {
        setState(_resetZoom);
      }
      return;
    }
    double clampAxis(double edge, double size, double view) {
      if (size >= view) return edge.clamp(view - size, 0.0);
      return (view - size) / 2; // smaller than the viewport: always centred
    }

    final w = imgRect.width * z;
    final h = imgRect.height * z;
    final left = clampAxis(imgRect.left * z + pan.dx, w, viewport.width);
    final top = clampAxis(imgRect.top * z + pan.dy, h, viewport.height);
    setState(() {
      _zoom = z;
      _pan = Offset(left - imgRect.left * z, top - imgRect.top * z);
    });
  }

  void _discardPixelated() {
    _pixelGen++;
    _pixelated?.dispose();
    _pixelated = null;
    _pixelating = false;
  }

  /// Build (once) the nearest-neighbour downsampled whole image the mosaic
  /// preview paints through clip paths. Generation-guarded against concurrent
  /// tier switches / rotations / batch loads.
  Future<void> _ensurePixelated() async {
    final src = _image;
    if (src == null || _pixelated != null || _pixelating) return;
    _pixelating = true;
    final gen = _pixelGen;
    try {
      final cell = _mosaicCell;
      final small = img.copyResize(
        src,
        width: (src.width / cell).round().clamp(1, src.width),
        height: (src.height / cell).round().clamp(1, src.height),
        interpolation: img.Interpolation.nearest,
      );
      final bytes = Uint8List.fromList(img.encodeJpg(small, quality: 80));
      final codec = await ui.instantiateImageCodec(bytes);
      final ui.Image frameImage;
      try {
        final frame = await codec.getNextFrame();
        frameImage = frame.image;
      } finally {
        // a failed getNextFrame must not leak the codec
        codec.dispose();
      }
      if (!mounted) {
        frameImage.dispose();
        return;
      }
      if (gen != _pixelGen) {
        // superseded by a tier switch / rotation / next image — drop it
        frameImage.dispose();
        return;
      }
      final old = _pixelated;
      setState(() => _pixelated = frameImage);
      old?.dispose();
    } catch (_) {
      // mosaic preview falls back to a flat placeholder; export still works
    } finally {
      if (gen == _pixelGen) _pixelating = false;
    }
  }

  bool _confirming = false; // guards the (async) confirm against double taps

  Future<void> _confirm() async {
    if (_confirming || _uploading) return;
    _confirming = true;
    try {
      final result = await _cropAndEncode();
      if (result == null) return;
      if (_isBatch) {
        await _batchConfirm(result);
      } else {
        if (mounted) Navigator.of(context).pop(result);
      }
    } finally {
      _confirming = false;
    }
  }

  /// Bake the strokes into the image (background isolate), crop to the active
  /// frame and JPEG-encode. Returns null if no image/crop is ready.
  Future<Uint8List?> _cropAndEncode() async {
    final image = _image;
    final crop = _crop;
    if (image == null || crop == null) return null;
    // strokes live in image space and are baked BEFORE cropping — parts
    // outside the frame are naturally discarded by copyCrop
    var work = image;
    if (_strokes.isNotEmpty) {
      work = await compute(
        _bakeStrokes,
        _BakeArgs(image: image, strokes: [for (final s in _strokes) s.toBake()]),
      );
    }
    final x = crop.left.round().clamp(0, work.width - 1);
    final y = crop.top.round().clamp(0, work.height - 1);
    final w = crop.width.round().clamp(1, work.width - x);
    final h = crop.height.round().clamp(1, work.height - y);
    final cropped = img.copyCrop(work, x: x, y: y, width: w, height: h);
    return _encode(cropped);
  }

  String _batchName() {
    final names = widget.batchNames;
    if (names != null && _currentIndex < names.length && names[_currentIndex].trim().isNotEmpty) {
      return names[_currentIndex];
    }
    // fallback: derive a deterministic name from the batch position
    final t = DateTime.now();
    String two(int n) => n.toString().padLeft(2, '0');
    return 'batch_${t.year}${two(t.month)}${two(t.day)}_${two(t.hour)}${two(t.minute)}${two(t.second)}_${_currentIndex + 1}.jpg';
  }

  /// Batch mode: crop the current image, block on a "上传中…" overlay while it
  /// uploads, then advance to the next image in-place. The final image pops
  /// back to the viewfinder with the number successfully uploaded.
  Future<void> _batchConfirm(Uint8List result) async {
    final upload = widget.onBatchUpload;
    if (upload == null) return;
    setState(() => _uploading = true);
    var ok = true;
    try {
      await upload(result, _batchName());
      _uploaded++;
    } catch (_) {
      ok = false;
    }
    if (!mounted) return;
    setState(() => _uploading = false);
    if (!ok) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('上传失败，已略过这张')),
      );
    }
    if (!mounted) return;
    if (_hasNext) {
      setState(() {
        _currentIndex++;
        _image = null;
        _crop = null;
        _displayBytes = null;
        _loading = true;
        _error = null;
      });
      await _load();
    } else {
      Navigator.of(context).pop(_uploaded);
    }
  }

  @override
  Widget build(BuildContext context) {
    final title = _isBatch ? '裁剪 ${_currentIndex + 1}/${widget.batch!.length}' : '裁剪';
    // Batch mode: the button advances to the next photo until the last one.
    final confirmLabel = _isBatch && _hasNext ? '下一张' : '完成';
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: const Color(0xEE101418),
        title: Text(title),
        leading: IconButton(
          icon: const Icon(Icons.close),
          // Batch mode: discards ALL remaining images (already-uploaded ones
          // stay), so it asks; single mode just drops this one photo.
          onPressed: () async {
            if (_isBatch && _hasNext) {
              final remaining = widget.batch!.length - _currentIndex;
              final ok = await showDialog<bool>(
                context: context,
                builder: (ctx) => AlertDialog(
                  title: const Text('丢弃剩余照片?'),
                  content: Text('将丢弃剩余 $remaining 张(含当前);已上传的不受影响。'),
                  actions: [
                    TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('继续裁剪')),
                    FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('丢弃')),
                  ],
                ),
              );
              if (ok != true) return;
            }
            if (context.mounted) Navigator.of(context).pop();
          },
        ),
        actions: [
          IconButton(
            tooltip: '顺时针旋转90°', // image.copyRotate(90) rotates clockwise
            icon: const Icon(Icons.rotate_90_degrees_cw),
            onPressed: _uploading ? null : _rotate90,
          ),
          TextButton(
            onPressed: _uploading ? null : () => _confirm(),
            child: Text(confirmLabel),
          ),
        ],
      ),
      body: Stack(
        children: [
          _loading
              ? const Center(child: CircularProgressIndicator(color: Colors.white54))
              : _error != null
                  ? Center(child: Text(_error!, style: const TextStyle(color: Colors.white70)))
                  : _buildCrop(),
          // zoom indicator/reset pill — top-right of the canvas, visible only
          // while zoomed in; tap returns to the original fit view
          if (!_loading && _error == null && _zoomed) _zoomResetButton(),
          // bottom: draw-mode bar (crop / pen / mosaic + undo) with the
          // stroke size/color rows only while a drawing mode is active AND
          // the user hasn't collapsed the panel via the main-bar toggle
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: SafeArea(
              top: false,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (_drawMode != _DrawMode.crop && _settingsOpen) _strokeSettings(),
                  _modeBar(),
                ],
              ),
            ),
          ),
          // Blocking "uploading" overlay for the batch crop→upload→next flow.
          if (_uploading)
            Positioned.fill(
              child: ColoredBox(
                color: Colors.black.withValues(alpha: 0.55),
                child: const Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      CircularProgressIndicator(color: Colors.white),
                      SizedBox(height: 16),
                      Text('上传中…', style: TextStyle(color: Colors.white, fontSize: 16)),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _modeBar() {
    Widget modeBtn(_DrawMode m, IconData icon, String label) {
      final active = _drawMode == m;
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 2),
        child: InkWell(
          borderRadius: BorderRadius.circular(10),
          // Active pen/mosaic tapped again toggles the secondary toolbar so it
          // stops covering the image; picking a different mode opens it.
          onTap: _uploading
              ? null
              : () {
                  if (_drawMode == m) {
                    if (m != _DrawMode.crop) _toggleSettings();
                    return;
                  }
                  _setDrawMode(m);
                },
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(
              color: active ? const Color(0xFF2A5D8F) : Colors.transparent,
              borderRadius: BorderRadius.circular(10),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(icon, size: 18, color: active ? Colors.white : Colors.white70),
                const SizedBox(width: 4),
                Text(label, style: TextStyle(fontSize: 12, color: active ? Colors.white : Colors.white70)),
              ],
            ),
          ),
        ),
      );
    }

    return Center(
      child: Container(
        margin: const EdgeInsets.only(bottom: 12),
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
        decoration: BoxDecoration(
          color: const Color(0xEE101418),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: Colors.white12),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            modeBtn(_DrawMode.crop, Icons.crop, '裁剪'),
            modeBtn(_DrawMode.pen, Icons.edit, '画笔'),
            modeBtn(_DrawMode.mosaic, Icons.blur_on, '马赛克'),
            const SizedBox(width: 6),
            IconButton(
              tooltip: '撤销一笔',
              // undo also retires the pixelated layer lazily? No — the layer
              // covers the WHOLE image, it stays valid regardless of strokes.
              onPressed: _strokes.isEmpty ? null : () => setState(() => _strokes.removeLast()),
              icon: const Icon(Icons.undo, size: 20, color: Colors.white70),
            ),
          ],
        ),
      ),
    );
  }

  /// Secondary toolbar: color swatches + a continuous size slider for the
  /// pen, a coarseness slider for mosaic. Fixed widths throughout so it never
  /// overflows narrow screens; hidden entirely via the main-bar toggle.
  Widget _strokeSettings() {
    final penActive = _drawMode == _DrawMode.pen;
    final slider = SizedBox(
      width: 148,
      height: 28,
      child: SliderTheme(
        data: SliderThemeData(
          trackHeight: 3,
          thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 9),
          overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
          padding: EdgeInsets.zero,
        ),
        child: penActive
            ? Slider(
                value: _penFrac.clamp(_penFracMin, _penFracMax),
                min: _penFracMin,
                max: _penFracMax,
                onChanged: _uploading ? null : _setPenFrac,
              )
            : Slider(
                value: _mosaicFrac.clamp(_mosaicFracMin, _mosaicFracMax),
                min: _mosaicFracMin,
                max: _mosaicFracMax,
                // rebuild the (expensive) pixelated layer only when the drag ends
                onChanged: _uploading ? null : (v) => _setMosaicFrac(v, commit: false),
                onChangeEnd: _uploading ? null : (v) => _setMosaicFrac(v, commit: true),
              ),
      ),
    );
    // live preview glyph at the left of the slider: pen = a dot in the
    // current color & size, mosaic = a square of the current block size
    final previewSize = penActive
        ? (_penFrac * 260).clamp(5.0, 34.0)
        : (_mosaicFrac * 260).clamp(6.0, 34.0);
    final preview = penActive
        ? Container(
            width: previewSize,
            height: previewSize,
            decoration: BoxDecoration(shape: BoxShape.circle, color: _penColors[_penColorIdx]),
          )
        : Container(
            width: previewSize,
            height: previewSize,
            decoration: BoxDecoration(
              color: Colors.white38,
              borderRadius: BorderRadius.circular(2),
            ),
          );
    return Center(
      child: Container(
        margin: const EdgeInsets.only(bottom: 8),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          color: const Color(0xEE101418),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: Colors.white12),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (penActive)
              // color swatches — one tight row, tap to pick, ring marks active
              Padding(
                padding: const EdgeInsets.only(bottom: 2),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (var i = 0; i < _penColors.length; i++)
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        child: InkWell(
                          customBorder: const CircleBorder(),
                          onTap: _uploading ? null : () => _setPenColor(i),
                          child: Container(
                            width: 26,
                            height: 26,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: _penColors[i],
                              border: Border.all(
                                color: _penColorIdx == i ? Colors.white : Colors.white24,
                                width: _penColorIdx == i ? 2 : 1,
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  width: 30,
                  child: Text(
                    penActive ? '大小' : '模糊',
                    style: const TextStyle(fontSize: 11, color: Colors.white70),
                  ),
                ),
                SizedBox(width: 34, height: 34, child: Center(child: preview)),
                slider,
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCrop() {
    return LayoutBuilder(
      builder: (context, constraints) {
        // null-guard BEFORE any math: between image loads (batch advance,
        // :594 reset) _crop is briefly null and _imgW/_imgH are 0 — the old
        // `_crop!` threw here and blanked the whole screen
        final crop = _crop;
        if (crop == null) return const SizedBox.shrink();
        // leave a margin so the corner handles never sit on the screen edge
        // where Android edge-gestures (back swipe / gesture nav) steal them.
        // 1.2.3: 18 → 32 — 100% 全画幅时四角正好落在图像边缘，30+ 才能
        // 把手柄（及其命中带）整个挪出系统返回手势区。
        const pad = 32.0;
        final avail = Size(constraints.maxWidth - pad * 2, constraints.maxHeight - pad * 2);
        final viewport = constraints.biggest;
        // fit-contain the image into the available area
        final scale = (avail.width / _imgW) < (avail.height / _imgH) ? avail.width / _imgW : avail.height / _imgH;
        final dw = _imgW * scale;
        final dh = _imgH * scale;
        final imgRect = Rect.fromLTWH((constraints.maxWidth - dw) / 2, (constraints.maxHeight - dh) / 2, dw, dh);
        // content-space crop rect (for gesture hit-testing) — the inverse of
        // the pan/zoom view transform is applied to gesture positions first,
        // so hit-testing runs in the SAME space as before zooming existed
        final cd = Rect.fromLTWH(
          imgRect.left + crop.left * scale,
          imgRect.top + crop.top * scale,
          crop.width * scale,
          crop.height * scale,
        );
        // imgRect-LOCAL crop rect (for the painter: canvas origin == imgRect top-left)
        final cropBox = Rect.fromLTWH(crop.left * scale, crop.top * scale, crop.width * scale, crop.height * scale);
        // display-space strokes for the painter (canvas origin == imgRect TL):
        // pen = smooth stroked centerline (+ a dot when it's a single tap),
        // mosaic = coverage outline to clip the pixelated layer through
        final displayStrokes = [
          for (final s in _strokes)
            if (s.mosaic)
              _DisplayStroke(
                mosaic: true,
                outline: _strokeOutline(
                  [for (final p in s.points) Offset(p.dx * scale, p.dy * scale)],
                  s.width * 2.2 * scale,
                ),
              )
            else
              _DisplayStroke(
                mosaic: false,
                color: Color(0xFF000000 | s.colorRgb),
                centerline: s.points.length > 1 ? _polylinePath([for (final p in s.points) Offset(p.dx * scale, p.dy * scale)]) : null,
                dot: s.points.length == 1 ? Offset(s.points.first.dx * scale, s.points.first.dy * scale) : null,
                lineWidth: s.width * scale,
              ),
        ];
        final drawing = _drawMode != _DrawMode.crop;
        return GestureDetector(
          // 1.2.3 fix: without an explicit behavior the detector defaults to
          // deferToChild, and the only hit-testable children live inside
          // imgRect. At 100% the corner handles sit exactly ON the image edge
          // (half of each square outside it), so presses on the outer half —
          // or anywhere on the screen-edge side — never reached onScaleStart
          // and the frame felt completely stuck. opaque makes the whole
          // canvas (including the margin around the image) draggable.
          behavior: HitTestBehavior.opaque,
          // scale gestures are a strict superset of pan: one finger drags
          // (draw / crop), two fingers pinch-zoom+pan the whole canvas.
          onScaleStart: (d) => _onScaleStart(d, imgRect, scale, drawing, cd),
          onScaleUpdate: (d) => _onScaleUpdate(d, imgRect, scale, drawing, cd, viewport),
          onScaleEnd: (d) {
            _lastPanDrawing = false;
            _mode = _none; // crop drag state must never survive a reconfigure
            _dragOrigin = null;
            _dragStartContent = null;
            // The recognizer fires end ALSO when going 2→1 fingers (then
            // re-fires start for the surviving finger with the scale reset) —
            // only reset the pinch bookkeeping when EVERY finger has lifted,
            // else the surviving finger would instantly start a stray stroke
            // or drag the crop frame.
            if (d.pointerCount == 0) {
              _pinchedThisGesture = false;
              _pinchStraySwept = false; // next pinch sweeps its own strays
            }
          },
          child: Stack(
            children: [
              // The zoom view: translate+scale the whole canvas. Stroke data,
              // the crop rect and the painter all stay in content space —
              // zoom only changes how that space is displayed.
              Transform(
                transform: Matrix4.identity()
                  ..translateByDouble(_pan.dx, _pan.dy, 0, 1)
                  ..scaleByDouble(_zoom, _zoom, _zoom, 1),
                child: Stack(
                  children: [
                    Positioned.fromRect(
                      rect: imgRect,
                      child: Image.memory(_displayBytes!, fit: BoxFit.fill, gaplessPlayback: true),
                    ),
                    Positioned.fromRect(
                      rect: imgRect,
                      child: CustomPaint(
                        painter: _CropPainter(
                          cropBox: cropBox,
                          zoomScale: 1.0 / _zoom, // frame/handles stay screen-sized
                          strokes: displayStrokes,
                          pixelated: _pixelated,
                          drawHandles: !drawing,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  void _onScaleStart(ScaleStartDetails d, Rect imgRect, double scale, bool drawing, Rect cd) {
    if (_uploading) return;
    if (d.pointerCount > 1) {
      _pinchedThisGesture = true; // only ever SET here; cleared on final lift
      _lastPanDrawing = false;
      if (!_pinchStraySwept) {
        _pinchStraySwept = true;
        _cancelPinchStrayDots();
      }
      _zoomBase = _zoom;
      _panBase = _pan;
      _focalStart = d.localFocalPoint;
      return;
    }
    // A finger surviving a pinch re-fires onStart (pointerCount==1, scale
    // reset) — ignore it until every finger lifts, else it would start a
    // stray stroke or drag the crop frame.
    if (_pinchedThisGesture) return;
    final content = _toContent(d.localFocalPoint);
    if (drawing) {
      _beginStroke(content, imgRect, scale);
    } else {
      _onPanStart(content, cd);
    }
  }

  void _onScaleUpdate(ScaleUpdateDetails d, Rect imgRect, double scale, bool drawing, Rect cd, Size viewport) {
    if (_uploading) return;
    if (d.pointerCount > 1) {
      // focal-anchored zoom: the content point under the gesture's starting
      // focus stays under the moving focus, so the pinch feels pinned
      if (!_pinchStraySwept) {
        // edge-triggered — Flutter may skip the re-issued onScaleStart when
        // the pointer count changes (end→start reconfiguration), so the
        // update path must sweep too, exactly once per pinch
        _pinchStraySwept = true;
        _cancelPinchStrayDots();
      }
      final z = (_zoomBase * d.scale).clamp(_zoomMin, _zoomMax);
      final anchor = (_focalStart - _panBase) / _zoomBase;
      _applyZoomPan(z, d.localFocalPoint - anchor * z, imgRect, viewport);
      return;
    }
    if (_pinchedThisGesture) {
      // the second finger lifted off a pinch — ignore the leftover pointer
      // until the gesture fully ends, else it would start a stray stroke or
      // drag the crop frame
      return;
    }
    if (drawing) {
      _extendStroke(_toContent(d.localFocalPoint), imgRect, scale);
    } else {
      _onPanUpdate(_toContent(d.localFocalPoint), scale);
    }
  }

  /// "Back to 1:1" pill, top-right of the canvas; only visible while zoomed.
  Widget _zoomResetButton() {
    return Positioned(
      top: 12,
      right: 12,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(20),
          onTap: _uploading ? null : () => setState(_resetZoom),
          child: Container(
            padding: const EdgeInsets.all(9),
            decoration: BoxDecoration(
              color: const Color(0xEE101418),
              shape: BoxShape.circle,
              border: Border.all(color: Colors.white12),
            ),
            child: const Icon(Icons.zoom_out_map, size: 20, color: Colors.white70),
          ),
        ),
      ),
    );
  }

  bool _lastPanDrawing = false;
  /// 1.2.3: crop drag is computed from the gesture's START rect + the total
  /// content-space displacement, not from per-frame deltas. Per-frame deltas
  /// had to be re-clamped on every move; at 100% (frame flush with the image)
  /// an outward nudge clamped to zero and the frame appeared glued in place.
  Rect? _dragOrigin;
  Offset? _dragStartContent;

  void _beginStroke(Offset local, Rect imgRect, double scale) {
    if (_image == null) return;
    // the gesture layer is opaque across the whole canvas now; keep strokes
    // from starting in the letterbox margin around the image
    if (!imgRect.contains(local)) return;
    final px = ((local.dx - imgRect.left) / scale).clamp(0.0, _imgW);
    final py = ((local.dy - imgRect.top) / scale).clamp(0.0, _imgH);
    final mosaic = _drawMode == _DrawMode.mosaic;
    if (mosaic) _ensurePixelated();
    _lastPanDrawing = true;
    setState(() {
      _strokes.add(_Stroke(
        mosaic: mosaic,
        points: [Offset(px, py)],
        width: mosaic ? _mosaicCell : _penWidth,
        colorRgb: _penColors[_penColorIdx].toARGB32() & 0xFFFFFF,
        createdMs: DateTime.now().millisecondsSinceEpoch,
      ));
    });
  }

  void _extendStroke(Offset local, Rect imgRect, double scale) {
    if (!_lastPanDrawing || _strokes.isEmpty) return;
    final px = ((local.dx - imgRect.left) / scale).clamp(0.0, _imgW);
    final py = ((local.dy - imgRect.top) / scale).clamp(0.0, _imgH);
    final s = _strokes.last;
    final last = s.points.last;
    // dedupe micro-jitter (screen-space ~2px, so divide by the zoom factor —
    // under zoom the same screen jitter maps to fewer content px)
    if ((Offset(px, py) - last).distance < 2 / _zoom) return;
    setState(() => s.points.add(Offset(px, py)));
  }

  void _onPanStart(Offset local, Rect cd) {
    // record the pre-drag frame + the content point the finger landed on;
    // every update below is derived from these two (stable under clamping)
    _dragOrigin = _crop;
    _dragStartContent = local;
    final handles = {
      _tl: cd.topLeft,
      _tr: cd.topRight,
      _bl: cd.bottomLeft,
      _br: cd.bottomRight,
    };
    // 1.2.3: 命中半径固定 48 屏幕像素（除以 zoom 保持手感不随放大变化）。
    // 不再额外要求触点落在 imgRect 内 —— 100% 时角点就在图像边缘，
    // 手指稍微压出画面一点点也必须能抓到。
    final grab = _kCropHandleGrab / _zoom;
    int? best;
    var bestDist = double.infinity;
    for (final e in handles.entries) {
      final d = (local - e.value).distance;
      if (d <= grab && d < bestDist) {
        bestDist = d;
        best = e.key;
      }
    }
    if (best != null) {
      _mode = best;
      return;
    }
    _mode = cd.contains(local) ? _move : _none;
  }

  void _onPanUpdate(Offset content, double scale) {
    if (_mode == _none) return;
    final origin = _dragOrigin;
    final start = _dragStartContent;
    if (origin == null || start == null) return; // mid-swap (batch advance)
    // total displacement since the gesture started, in image px
    final dx = (content.dx - start.dx) / scale;
    final dy = (content.dy - start.dy) / scale;
    const minSz = 24.0;
    double l = origin.left, t = origin.top, r = origin.right, b = origin.bottom;
    if (_mode == _move) {
      l += dx;
      t += dy;
      r += dx;
      b += dy;
      // keep whole frame inside image
      if (l < 0) { r -= l; l = 0; }
      if (t < 0) { b -= t; t = 0; }
      if (r > _imgW) { l -= r - _imgW; r = _imgW; }
      if (b > _imgH) { t -= b - _imgH; b = _imgH; }
    } else {
      // resize the dragged corner, clamped inside image and min size
      if (_mode == _tl || _mode == _bl) l = (origin.left + dx).clamp(0.0, origin.right - minSz);
      if (_mode == _tr || _mode == _br) r = (origin.right + dx).clamp(origin.left + minSz, _imgW);
      if (_mode == _tl || _mode == _tr) t = (origin.top + dy).clamp(0.0, origin.bottom - minSz);
      if (_mode == _bl || _mode == _br) b = (origin.bottom + dy).clamp(origin.top + minSz, _imgH);
    }
    setState(() => _crop = Rect.fromLTRB(l, t, r, b));
  }
}

/// Stroke already converted to display space (canvas origin == image TL).
class _DisplayStroke {
  _DisplayStroke({
    required this.mosaic,
    this.outline,
    this.centerline,
    this.dot,
    this.lineWidth = 0,
    this.color = const Color(0xFFE5484D),
  });
  final bool mosaic;
  /// Mosaic only: coverage outline the pixelated layer is clipped through.
  final Path? outline;
  /// Pen only: polyline centerline, painted with a round-cap stroke.
  final Path? centerline;
  /// Pen only: single-tap stroke = one dot at this position.
  final Offset? dot;
  /// Pen only: stroke width in display px.
  final double lineWidth;
  /// Pen only: marker color (matches what the exporter bakes).
  final Color color;
}

class _CropPainter extends CustomPainter {
  final Rect cropBox; // relative to the canvas origin (== image display box)
  /// 1 / zoom — shrinks frame stroke & corner handles by the view zoom so
  /// they keep a constant on-screen size while the image is magnified.
  final double zoomScale;
  final List<_DisplayStroke> strokes;
  final ui.Image? pixelated;
  final bool drawHandles;
  _CropPainter({
    required this.cropBox,
    this.zoomScale = 1.0,
    this.strokes = const [],
    this.pixelated,
    this.drawHandles = true,
  });
  @override
  void paint(Canvas canvas, Size size) {
    // dim outside the frame — canvas coords are LOCAL to the image box
    final dim = Paint()..color = Colors.black.withValues(alpha: 0.55);
    final r = cropBox;
    canvas.drawPath(
      Path()
        ..addRect(Rect.fromLTWH(0, 0, size.width, size.height))
        ..addRect(r)
        ..fillType = PathFillType.evenOdd,
      dim,
    );
    // strokes paint OVER the dim veil so marks stay readable outside the frame
    for (final s in strokes) {
      if (s.mosaic) {
        final outline = s.outline;
        if (outline == null) continue;
        final px = pixelated;
        canvas.save();
        canvas.clipPath(outline);
        if (px != null) {
          // stretch the pixelated whole image over the display box — the clip
          // reveals the blocky version of exactly what's underneath
          canvas.drawImageRect(
            px,
            Rect.fromLTWH(0, 0, px.width.toDouble(), px.height.toDouble()),
            Rect.fromLTWH(0, 0, size.width, size.height),
            Paint(),
          );
        } else {
          // pixelated layer still decoding: neutral placeholder
          canvas.drawPath(outline, Paint()..color = Colors.white24);
        }
        canvas.restore();
      } else {
        // pen: ONE smooth round-cap/round-join stroke along the centerline
        // (per-segment rounded rects used to read as chained boxes)
        final paint = Paint()
          ..color = s.color
          ..style = PaintingStyle.stroke
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round
          ..strokeWidth = s.lineWidth;
        final cl = s.centerline;
        if (cl != null) canvas.drawPath(cl, paint);
        final d = s.dot;
        if (d != null) {
          canvas.drawCircle(d, s.lineWidth / 2, Paint()..color = s.color);
        }
      }
    }
    // crop frame (stroke width compensated for zoom so it stays 2 screen px)
    final frame = Paint()
      ..color = Colors.white
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2 * zoomScale;
    canvas.drawRect(r, frame);
    // corner handles: inward L-brackets (plus a small knob). Visual size stays
    // constant on screen; the grab radius is larger (see _onPanStart). Drawing
    // the arms INWARD matters at 100%: the corner itself sits on the image
    // edge, but the visible/draggable affordance reaches well inside.
    if (!drawHandles) return;
    final hs = _kCropHandleVisual * zoomScale; // knob side, screen-constant
    final arm = 20 * zoomScale;
    final half = hs / 2;
    final handlePaint = Paint()
      ..color = Colors.white
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3 * zoomScale
      ..strokeCap = StrokeCap.round;
    // knob fill so the exact corner is still obvious at a glance
    final knobPaint = Paint()..color = Colors.white;
    for (final p in [r.topLeft, r.topRight, r.bottomLeft, r.bottomRight]) {
      final l = (p.dx - r.left).abs() < 0.5; // left column?
      final t = (p.dy - r.top).abs() < 0.5; // top row?
      final hx = l ? 1 : -1; // arm directions point into the frame
      final vy = t ? 1 : -1;
      canvas.drawLine(p, p.translate(hx * arm, 0), handlePaint);
      canvas.drawLine(p, p.translate(0, vy * arm), handlePaint);
      // knob tucked fully inside the frame (corner-relative, clamped): at
      // 100% the centered version would overhang the image and sit under the
      // system edge-gesture strip.
      canvas.drawRect(
        Rect.fromLTWH(
          (p.dx - half).clamp(r.left, r.right - hs),
          (p.dy - half).clamp(r.top, r.bottom - hs),
          hs,
          hs,
        ),
        knobPaint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _CropPainter old) =>
      old.cropBox != cropBox ||
      old.zoomScale != zoomScale ||
      !identical(old.strokes, strokes) ||
      !identical(old.pixelated, pixelated) ||
      old.drawHandles != drawHandles;
}
