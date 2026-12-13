import 'dart:io';

import 'package:flutter/material.dart';

import '../core/global_link.dart';
import 'theme_tokens.dart';

/// 工作会话页的背景层（仅这一页使用）.
///
/// `_ChatView` wraps its Scaffold with this widget; no other page mounts it,
/// so the wallpaper never leaks into the tab shell / settings / history.
/// Two visual states:
///
/// - no wallpaper (or the stored file is gone): a full-screen solid layer of
///   `PLColors.scaffoldBg`.
/// - wallpaper installed: the pre-cropped JPEG (core/wallpaper.dart) fills the
///   screen under `BoxFit.cover`, with a black scrim of [globalWallpaperDim]
///   on top to keep text legible.
///
/// The layer stack is deliberately FIXED (every slot always present) so the
/// `child` subtree — the whole Navigator / every page's State — is never
/// re-created when the wallpaper is toggled or the scrim slider moves.
/// The image is decoded once at the screen's physical width (`cacheWidth`),
/// not at the source photo's size.
class AppBackdrop extends StatelessWidget {
  final Widget child;
  const AppBackdrop({super.key, required this.child});

  static const solidKey = ValueKey('app-backdrop-solid');
  static const imageKey = ValueKey('app-backdrop-image');
  static const scrimKey = ValueKey('app-backdrop-scrim');

  @override
  Widget build(BuildContext context) {
    final colors = PLColors.of(context);
    return ValueListenableBuilder<String?>(
      valueListenable: globalWallpaperPath,
      builder: (context, path, _) => ValueListenableBuilder<double>(
        valueListenable: globalWallpaperDim,
        builder: (context, dim, __) {
          // 2026-12-12 晚：遮罩跟随主题。
          // - 暗色：黑色压暗壁纸（用户滑条原值），浅色字可读。
          // - 亮色：白色提亮壁纸（滑条 ×0.8，上限 0.55），深色字可读。
          //   深色壁纸在亮色主题下不能只靠「少压一点黑」——那仍是深底 +
          //   深字。白色遮罩才能把深壁纸变成截图 App 那种浅底观感。
          final dark = Theme.of(context).brightness == Brightness.dark;
          final scrimColor = dark
              ? Colors.black.withValues(alpha: dim.clamp(0.0, 0.7))
              : Colors.white.withValues(alpha: (dim * 0.8).clamp(0.0, 0.55));
          final file = (path == null || path.isEmpty) ? null : File(path);
          final hasWallpaper = file != null && file.existsSync();
          final dpr = MediaQuery.devicePixelRatioOf(context);
          final physicalWidth =
              (MediaQuery.sizeOf(context).width * dpr).round();
          final cacheWidth = physicalWidth > 0 ? physicalWidth : null;
          return Stack(
            fit: StackFit.expand,
            children: [
              // Base: theme solid. Also the fallback while the image decodes,
              // when the file is missing, and on decode errors.
              ColoredBox(key: solidKey, color: colors.scaffoldBg),
              RepaintBoundary(
                child: hasWallpaper
                    ? Image.file(
                        file,
                        key: imageKey,
                        fit: BoxFit.cover,
                        cacheWidth: cacheWidth,
                        gaplessPlayback: true,
                        errorBuilder: (_, __, ___) =>
                            ColoredBox(color: colors.scaffoldBg),
                      )
                    : const SizedBox.shrink(),
              ),
              // Scrim: always present (alpha 0 when unset) so the child slot
              // below never shifts.
              IgnorePointer(
                child: ColoredBox(
                  key: scrimKey,
                  color: hasWallpaper ? scrimColor : Colors.transparent,
                ),
              ),
              // Keyed so reconciliation can never re-inflate the Navigator
              // when the layers above flip between states.
              KeyedSubtree(key: const ValueKey('app-backdrop-child'), child: child),
            ],
          );
        },
      ),
    );
  }
}
