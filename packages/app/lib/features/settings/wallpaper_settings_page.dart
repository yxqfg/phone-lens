import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';

import '../../core/api.dart';
import '../../core/gallery_pick.dart';
import '../../core/global_link.dart';
import '../../core/wallpaper.dart';
import '../../ui/theme_tokens.dart';
import 'settings_screen.dart' show SectionHeader;

/// 「壁纸」设置页（B 批）：上传一张图片作为工作会话流的背景。
///
/// 选图 → [installWallpaper] 在后台 isolate 里按屏幕宽高比居中裁切、缩放到
/// 屏幕物理宽度并编码为 JPEG → 路径写 store + globalWallpaperPath（dual
/// write）。壁纸只在工作会话流（_ChatView）内生效，其它页面保持原样。
class WallpaperSettingsPage extends StatefulWidget {
  final LensStore store;
  const WallpaperSettingsPage({super.key, required this.store});

  @override
  State<WallpaperSettingsPage> createState() => _WallpaperSettingsPageState();
}

class _WallpaperSettingsPageState extends State<WallpaperSettingsPage> {
  bool _busy = false;

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), duration: const Duration(seconds: 2)),
    );
  }

  Future<void> _pickWallpaper() async {
    if (_busy) return;
    XFile? picked;
    try {
      picked = await ImagePicker().pickImage(source: ImageSource.gallery);
    } catch (e) {
      _toast('打开相册失败：$e');
      return;
    }
    if (picked == null) return; // user cancelled the picker
    if (!mounted) return;

    // Capture the screen metrics BEFORE the awaits (context may be gone
    // afterwards); the crop matches exactly what AppBackdrop renders.
    final size = MediaQuery.sizeOf(context);
    final dpr = MediaQuery.devicePixelRatioOf(context);
    setState(() => _busy = true);
    try {
      final bytes = await readPickedBytes(picked);
      final file = await installWallpaper(
        bytes,
        aspectRatio: size.aspectRatio,
        targetWidth: (size.width * dpr).round(),
      );
      await widget.store.setWallpaperPath(file.path);
      globalWallpaperPath.value = file.path;
      if (!mounted) return;
      setState(() {});
      _toast('壁纸已设置');
    } catch (e) {
      if (!mounted) return;
      _toast('设置壁纸失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _removeWallpaper() async {
    if (_busy) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('移除壁纸？'),
        content: const Text('将删除已安装的壁纸图片，恢复纯色背景。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('移除'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _busy = true);
    try {
      await removeWallpaper();
    } catch (_) {
      // Missing/unreadable file: clearing the visible state below is the
      // user's intent, so don't block it on the delete.
    }
    await widget.store.setWallpaperPath(null);
    globalWallpaperPath.value = null;
    if (!mounted) return;
    setState(() => _busy = false);
    _toast('壁纸已移除');
  }

  /// Live scrim update: the notifier paints AppBackdrop immediately, the
  /// store write persists the choice across restarts.
  void _setDim(double v) {
    final dim = v.clamp(0.0, 0.7);
    globalWallpaperDim.value = dim;
    unawaited(widget.store.setWallpaperDim(dim));
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final colors = PLColors.of(context);
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final screenAspect = MediaQuery.sizeOf(context).aspectRatio;
    final dim = globalWallpaperDim.value.clamp(0.0, 0.7);

    return Scaffold(
      appBar: AppBar(title: const Text('壁纸')),
      body: ValueListenableBuilder<String?>(
        valueListenable: globalWallpaperPath,
        builder: (context, path, _) {
          final hasWallpaper = path != null && path.isNotEmpty;
          return ListView(
            padding: const EdgeInsets.only(bottom: 24),
            children: [
              const SectionHeader('壁纸'),
              // 预览卡：按屏幕比例裁切后的真实效果。
              Container(
                margin: const EdgeInsets.fromLTRB(12, 4, 12, 6),
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: colors.containerBg,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(
                    color: colors.divider.withValues(alpha: .5),
                    width: .5,
                  ),
                ),
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 400),
                    child: AspectRatio(
                      aspectRatio: screenAspect,
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(12),
                        child: hasWallpaper
                            ? Image.file(
                                File(path),
                                fit: BoxFit.cover,
                                cacheWidth: (240 * dpr).round(),
                                errorBuilder: (_, __, ___) =>
                                    _emptyPreview(colors),
                              )
                            : _emptyPreview(colors),
                      ),
                    ),
                  ),
                ),
              ),
              // 选择/移除按钮区（单独一块卡，避免预览卡过长）。
              Container(
                margin: const EdgeInsets.fromLTRB(12, 6, 12, 6),
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: colors.containerBg,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(
                    color: colors.divider.withValues(alpha: .5),
                    width: .5,
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: FilledButton.icon(
                            onPressed: _busy ? null : _pickWallpaper,
                            icon: _busy
                                ? const SizedBox(
                                    width: 16,
                                    height: 16,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                    ),
                                  )
                                : const Icon(
                                    Icons.photo_library_outlined,
                                    size: 18,
                                  ),
                            label: Text(_busy ? '正在处理…' : '选择壁纸'),
                          ),
                        ),
                        if (hasWallpaper) ...[
                          const SizedBox(width: 10),
                          OutlinedButton.icon(
                            onPressed: _busy ? null : _removeWallpaper,
                            style: OutlinedButton.styleFrom(
                              foregroundColor: colors.danger,
                              side: BorderSide(
                                color: colors.danger.withValues(alpha: 0.5),
                              ),
                            ),
                            icon: const Icon(Icons.delete_outline, size: 18),
                            label: const Text('移除壁纸'),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 10),
                    Text(
                      '壁纸自动按屏幕比例居中裁切，在工作会话页生效；取景、裁剪与图片查看页保持黑色不透明。',
                      style: TextStyle(
                        fontSize: 11,
                        height: 1.4,
                        color: colors.textTertiary,
                      ),
                    ),
                  ],
                ),
              ),
              const SectionHeader('遮罩强度'),
              Container(
                margin: const EdgeInsets.fromLTRB(12, 4, 12, 8),
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: colors.containerBg,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(
                    color: colors.divider.withValues(alpha: .5),
                    width: .5,
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          '遮罩强度',
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color: colors.textPrimary,
                          ),
                        ),
                        Text(
                          '${(dim * 100).round()}%',
                          style: TextStyle(
                            fontSize: 12,
                            color: colors.textSecondary,
                          ),
                        ),
                      ],
                    ),
                    Slider(
                      value: dim,
                      min: 0,
                      max: 0.7,
                      onChanged: _setDim,
                    ),
                    Text(
                      '遮罩越强文字越清晰，越弱壁纸越明显（默认 ${(LensStore.wallpaperDimDefault * 100).round()}%）。',
                      style: TextStyle(
                        fontSize: 11,
                        color: colors.textDisabled,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _emptyPreview(PLColors colors) {
    return ColoredBox(
      // 低透明度底衬：与卡片同色系、只作空态占位。
      color: colors.containerBg.withValues(alpha: .30),
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.wallpaper, size: 38, color: colors.textTertiary),
              const SizedBox(height: 10),
              Text(
                '未设置壁纸',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: colors.textPrimary,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                '选择一张图片\n自动按屏幕比例居中裁切',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 11,
                  height: 1.4,
                  color: colors.textSecondary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
