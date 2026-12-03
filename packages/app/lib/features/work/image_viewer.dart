import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:gal/gal.dart';

/// 对话流图片的全屏查看页：双指缩放、双击缩放、保存到相册。
///
/// 只服务 Markdown 图片（会话内本地回源 / data: / 远程 URL）。本地与 data:
/// 直接带 bytes 进来；远程在保存时才从已解码的 [NetworkImage] 取字节，不会
/// 为「保存」再发一次独立请求。
class WorkImageViewerPage extends StatefulWidget {
  const WorkImageViewerPage({
    super.key,
    this.bytes,
    this.networkUrl,
    this.title,
  }) : assert(bytes != null || networkUrl != null, '图片查看器需要 bytes 或 networkUrl');

  final Uint8List? bytes;
  final String? networkUrl;
  final String? title;

  @override
  State<WorkImageViewerPage> createState() => _WorkImageViewerPageState();
}

class _WorkImageViewerPageState extends State<WorkImageViewerPage> {
  final TransformationController _transform = TransformationController();
  bool _saving = false;

  @override
  void dispose() {
    _transform.dispose();
    super.dispose();
  }

  void _toggleZoom() {
    final zoomed = _transform.value.getMaxScaleOnAxis() > 1.01;
    _transform.value = zoomed
        ? Matrix4.identity()
        : Matrix4.diagonal3Values(2.5, 2.5, 1);
  }

  Future<void> _save() async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      var bytes = widget.bytes;
      if (bytes == null) {
        final url = widget.networkUrl;
        bytes = url == null ? null : await _networkBytes(url);
      }
      if (bytes == null || bytes.isEmpty) throw StateError('图片数据不可用');
      // 时间戳命名：避免同名图片在相册里被当成同一文件反复覆盖。
      await Gal.putImageBytes(bytes, name: 'lens_${DateTime.now().millisecondsSinceEpoch}');
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已保存到相册')),
      );
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('保存失败,请重试')),
      );
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  /// 从 Flutter 已解码的 [NetworkImage] 取原始像素并转成 PNG 字节。
  /// 复用 imageCache（同一个 URL 在消息里已经显示过），保存不额外发请求。
  Future<Uint8List?> _networkBytes(String url) async {
    final completer = Completer<Uint8List?>();
    final stream = NetworkImage(url).resolve(const ImageConfiguration());
    late final ImageStreamListener listener;
    listener = ImageStreamListener(
      (info, _) async {
        try {
          final data = await info.image.toByteData(format: ui.ImageByteFormat.png);
          if (!completer.isCompleted) {
            completer.complete(data?.buffer.asUint8List());
          }
        } catch (_) {
          if (!completer.isCompleted) completer.complete(null);
        } finally {
          stream.removeListener(listener);
        }
      },
      onError: (_, __) {
        if (!completer.isCompleted) completer.complete(null);
        stream.removeListener(listener);
      },
    );
    stream.addListener(listener);
    return completer.future.timeout(
      const Duration(seconds: 15),
      onTimeout: () => null,
    );
  }

  Widget _picture() {
    final bytes = widget.bytes;
    if (bytes != null) {
      return Image.memory(bytes, fit: BoxFit.contain, gaplessPlayback: true);
    }
    return Image.network(
      widget.networkUrl!,
      fit: BoxFit.contain,
      loadingBuilder: (ctx, child, progress) {
        if (progress == null) return child;
        return const Center(
          child: SizedBox(
            width: 24,
            height: 24,
            child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white70),
          ),
        );
      },
      errorBuilder: (_, __, ___) => const Center(
        child: Icon(Icons.image_not_supported_outlined, color: Colors.white54, size: 34),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      extendBodyBehindAppBar: true,
      appBar: AppBar(
        backgroundColor: Colors.black.withValues(alpha: 0.35),
        foregroundColor: Colors.white,
        elevation: 0,
        title: Text(
          widget.title ?? '图片查看',
          style: const TextStyle(fontSize: 15),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      ),
      body: Stack(
        children: [
          Positioned.fill(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onDoubleTap: _toggleZoom,
              child: InteractiveViewer(
                transformationController: _transform,
                minScale: 1,
                maxScale: 6,
                child: Center(child: _picture()),
              ),
            ),
          ),
          Positioned(
            left: 0,
            right: 0,
            bottom: 28,
            child: Center(
              child: FilledButton.icon(
                onPressed: _saving ? null : _save,
                icon: _saving
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                      )
                    : const Icon(Icons.save_alt, size: 18),
                label: const Text('保存到相册'),
                style: FilledButton.styleFrom(
                  backgroundColor: Colors.black.withValues(alpha: 0.55),
                  foregroundColor: Colors.white,
                  disabledBackgroundColor: Colors.black.withValues(alpha: 0.4),
                  padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 12),
                  shape: const StadiumBorder(side: BorderSide(color: Colors.white24)),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
