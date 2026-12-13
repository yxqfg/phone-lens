import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as img;
import 'package:path_provider/path_provider.dart';

/// Global wallpaper install / remove (B 批基础设施).
///
/// The user picks a photo; the app center-crops it to the SCREEN aspect ratio
/// and downscales it to the screen's physical width, then stores the JPEG
/// under the app documents dir:
///
///   `<documents>/wallpaper/wallpaper_<timestamp>.jpg`
///
/// Only the path is persisted (LensStore.wallpaperPath); MaterialApp's
/// AppBackdrop paints the file full-screen behind every route.
///
/// WHY the timestamp instead of a fixed `wallpaper.jpg`: Flutter's ImageCache
/// keys `FileImage`/`ResizeImage` by PATH. Overwriting a fixed filename would
/// keep showing the already-decoded OLD bitmap for the rest of the session
/// (and a path-equal ValueNotifier would not even notify its listeners).
/// A fresh path per install makes replacement instant and cache-proof. The
/// previous file(s) are deleted right after the new one lands, so the
/// directory still holds exactly one wallpaper.
const String wallpaperDirName = 'wallpaper';
const String wallpaperFileNamePrefix = 'wallpaper';
const String wallpaperFileExtension = '.jpg';

/// JPEG quality for the installed wallpaper (visually lossless at the
/// downscaled size, ~150-400 KB for a phone screen).
const int wallpaperJpegQuality = 88;

/// True for every file this module ever wrote (current timestamped names and
/// the old fixed `wallpaper.jpg`), so install/remove can sweep stale copies.
bool _isWallpaperFileName(String name) =>
    name.startsWith(wallpaperFileNamePrefix) &&
    name.endsWith(wallpaperFileExtension);

/// Delete every wallpaper file inside [dir] except [keep] (best effort).
Future<void> _sweepWallpaperDir(Directory dir, {File? keep}) async {
  if (!await dir.exists()) return;
  // Compare NAMES, not paths: `dir.list()` yields platform separators
  // (backslashes on Windows) while the just-written File was built with '/',
  // so a path comparison would delete the new file too.
  final keepName = keep?.uri.pathSegments.last;
  try {
    await for (final entry in dir.list(followLinks: false)) {
      if (entry is! File) continue;
      final name = entry.uri.pathSegments.last;
      if (keepName != null && name == keepName) continue;
      if (!_isWallpaperFileName(name)) continue;
      try {
        await entry.delete();
      } catch (_) {
        // Locked/permission-denied leftovers must not abort the install.
      }
    }
  } catch (_) {
    // Unreadable dir: the new wallpaper is already written, keep it.
  }
}

/// Isolate entry point: `compute` takes one positional message, so the three
/// crop parameters travel as a record (records are sendable across isolates).
Uint8List _cropWallpaperIsolate((Uint8List, double, int) args) =>
    cropWallpaperBytes(args.$1, aspectRatio: args.$2, targetWidth: args.$3);

/// Center-crop [bytes] to [aspectRatio] (width / height) and downscale to
/// [targetWidth], returning an encoded JPEG.
///
/// Pure and isolate-friendly (no I/O, no plugins) — unit tests call it
/// directly. Rules:
/// - the crop box is the largest centered rectangle matching [aspectRatio];
/// - the output width is `min(targetWidth, cropped width)` — never upscaled;
/// - the output height is derived from the same aspect ratio, so the image
///   fills the screen exactly under `BoxFit.cover`.
///
/// Throws [FormatException] when the bytes cannot be decoded (corrupt/unsup-
/// ported image) — callers show that message to the user. Very large photos
/// (>40 MP) are still decoded directly here; the call runs on a worker
/// isolate, so the UI never blocks, and an OOM/decoder failure surfaces as
/// that same explicit exception.
Uint8List cropWallpaperBytes(
  Uint8List bytes, {
  required double aspectRatio,
  required int targetWidth,
}) {
  if (aspectRatio <= 0 || !aspectRatio.isFinite) {
    throw ArgumentError.value(aspectRatio, 'aspectRatio', '必须是正数');
  }
  final img.Image decoded;
  try {
    final d = img.decodeImage(bytes);
    if (d == null) {
      throw const FormatException('无法解码所选图片，请换一张重试');
    }
    decoded = d;
  } on FormatException {
    rethrow;
  } catch (e) {
    // Some decoders throw RangeError/ImageException on truncated or corrupt
    // data instead of returning null — normalize everything to one explicit
    // message the settings page can show verbatim.
    throw FormatException('无法解码所选图片，请换一张重试（$e）');
  }
  // Gallery photos often carry an EXIF orientation tag; resolve it BEFORE
  // cropping so the crop box is applied to the upright image.
  img.Image src;
  try {
    src = img.bakeOrientation(decoded);
  } catch (_) {
    // Missing/broken EXIF: keep the decoded pixels as-is.
    src = decoded;
  }
  final srcW = src.width;
  final srcH = src.height;

  // Largest centered crop box matching the target aspect ratio.
  var cropW = srcW;
  var cropH = srcH;
  if (srcW / srcH > aspectRatio) {
    // Source is wider than the target: trim left/right.
    cropW = (srcH * aspectRatio).round();
  } else {
    // Source is taller: trim top/bottom.
    cropH = (srcW / aspectRatio).round();
  }
  cropW = cropW.clamp(1, srcW);
  cropH = cropH.clamp(1, srcH);
  final cropX = ((srcW - cropW) / 2).round();
  final cropY = ((srcH - cropH) / 2).round();

  final cropped = img.copyCrop(
    src,
    x: cropX,
    y: cropY,
    width: cropW,
    height: cropH,
  );

  // Downscale to the screen's physical width (never upscale).
  final outW = targetWidth.clamp(1, cropW);
  final outH = (outW / aspectRatio).round().clamp(1, cropH);
  final resized = (outW == cropW && outH == cropH)
      ? cropped
      : img.copyResize(
          cropped,
          width: outW,
          height: outH,
          interpolation: img.Interpolation.linear,
        );

  return Uint8List.fromList(
    img.encodeJpg(resized, quality: wallpaperJpegQuality),
  );
}

/// Crop + encode [bytes] on a worker isolate, then write the JPEG to a fresh
/// `wallpaper/wallpaper_<timestamp>.jpg` under the app documents dir
/// (creating the dir, deleting the previous wallpaper) and return the file.
///
/// [aspectRatio] is the screen width/height; [targetWidth] its physical pixel
/// width. [targetDir] overrides the app documents directory (tests only).
Future<File> installWallpaper(
  Uint8List bytes, {
  required double aspectRatio,
  required int targetWidth,
  Directory? targetDir,
}) async {
  final jpeg = await compute(
    _cropWallpaperIsolate,
    (bytes, aspectRatio, targetWidth),
  );
  final docs = targetDir ?? await getApplicationDocumentsDirectory();
  final dir = Directory('${docs.path}/$wallpaperDirName');
  await dir.create(recursive: true);
  final stamp = DateTime.now().microsecondsSinceEpoch;
  final file =
      File('${dir.path}/${wallpaperFileNamePrefix}_$stamp$wallpaperFileExtension');
  await file.writeAsBytes(jpeg, flush: true);
  // Only now that the new file is safely on disk, drop the old one(s).
  await _sweepWallpaperDir(dir, keep: file);
  return file;
}

/// Delete every installed wallpaper file (missing files = no-op).
///
/// Persisting the cleared state (store + notifier) is the caller's job — the
/// settings page removes the file, then `setWallpaperPath(null)` and
/// `globalWallpaperPath.value = null` so every listener updates.
Future<void> removeWallpaper({Directory? targetDir}) async {
  final docs = targetDir ?? await getApplicationDocumentsDirectory();
  await _sweepWallpaperDir(Directory('${docs.path}/$wallpaperDirName'));
}
