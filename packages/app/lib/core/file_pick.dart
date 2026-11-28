import 'package:flutter/services.dart';

/// One file chosen by the user, already read into memory.
///
/// Named [PickedLocalFile] rather than `PickedFile` because image_picker
/// exports a class of that name and this one is imported into the composer
/// screen alongside it.
class PickedLocalFile {
  const PickedLocalFile({required this.name, required this.bytes});
  final String name;
  final Uint8List bytes;

  int get length => bytes.length;
}

const MethodChannel _channel = MethodChannel('lensmate/filepicker');

/// Open the system document picker and read the chosen files.
///
/// Why native instead of a plugin: this app builds with AGP 9 +
/// `android.builtInKotlin=false`, a combination where every published
/// `file_picker` release fails to compile its own Kotlin sources (older ones
/// skip applying the Kotlin plugin under AGP 9; newer ones read
/// `android.builtInKotlin` from their own Gradle project and cannot see this
/// app's gradle.properties). The Storage Access Framework is part of Android
/// itself — `ACTION_OPEN_DOCUMENT` needs no plugin, no permission, and works
/// the same on every ROM.
///
/// Returns an empty list when the user cancels. Throws [PlatformException] when
/// the picker or the read genuinely fails, so the caller can show why.
Future<List<PickedLocalFile>> pickFilesNative({bool multiple = true}) async {
  final raw = await _channel.invokeMethod<List<dynamic>>('pickFiles', {'multiple': multiple});
  if (raw == null) return const [];
  final out = <PickedLocalFile>[];
  for (final item in raw) {
    if (item is! Map) continue;
    final name = item['name']?.toString();
    final bytes = item['bytes'];
    if (name == null || bytes is! Uint8List || bytes.isEmpty) continue;
    out.add(PickedLocalFile(name: name, bytes: bytes));
  }
  return out;
}
