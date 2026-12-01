/// Markdown 图片目标归一化(纯函数,单测覆盖)。
///
/// 背景:模型回复里的图片只是 Markdown 文本中的一个目标 —— 桌面 DSH 在渲染
/// 前用 `pathImages` 把它改写成宿主的 `api/file?path=` HTTP URL,而 App 之前把
/// 目标原样交给 `gpt_markdown`,后者默认构造 `NetworkImage`,于是
/// `C:\...\sigmoid.png`(盘符 `c:` 被当成 scheme)、`file:///...`、相对路径全部
/// 加载失败,落成灰色破图。
///
/// 这里只做"这是哪一类目标"的判定与本地路径归一化,不碰 IO:
/// 远程 URL 交给 Image.network,data: 交给 Image.memory,本地路径交给
/// WorkStore 的 file_read 回源。
library;

enum MarkdownImageKind {
  /// http(s) 等可直接交给 NetworkImage 的目标。
  remote,

  /// data:image/... 内联数据。
  data,

  /// 会话工作目录内(或工作目录相对的)本地文件路径。
  local,

  /// 空、锚点、非图片 data:、无法解析的 file: 等 —— 直接渲染占位。
  invalid,
}

class MarkdownImageTarget {
  const MarkdownImageTarget(this.kind, this.value);

  final MarkdownImageKind kind;

  /// remote/data: 原样 URL;local: 已归一化的路径(正斜杠、百分号解码一次)。
  final String value;

  @override
  String toString() => 'MarkdownImageTarget($kind, $value)';
}

final _windowsAbs = RegExp(r'^[A-Za-z]:[\\/]');
final _scheme = RegExp(r'^[A-Za-z][A-Za-z0-9+.\-]*:');
final _leadingAngles = RegExp(r'^<(.*)>$');

/// 解析 `gpt_markdown` 交给 imageBuilder 的目标字符串。
///
/// 注意:plusparse 已经剥掉过一次 `<...>`、解码过 HTML entity、并解过反斜杠
/// 转义;这里再防御性处理一次包裹尖括号,不重复 decode entity。
MarkdownImageTarget resolveMarkdownImageTarget(String raw) {
  var s = raw.trim();
  if (s.isEmpty || s.startsWith('#')) return const MarkdownImageTarget(MarkdownImageKind.invalid, '');

  final angled = _leadingAngles.firstMatch(s);
  if (angled != null) s = angled.group(1)!.trim();
  if (s.isEmpty) return const MarkdownImageTarget(MarkdownImageKind.invalid, '');

  final lower = s.toLowerCase();

  if (lower.startsWith('data:')) {
    // 只有 data:image/ 能交给 Image.memory;data:text/... 之类不是图片。
    return lower.startsWith('data:image/')
        ? MarkdownImageTarget(MarkdownImageKind.data, s)
        : const MarkdownImageTarget(MarkdownImageKind.invalid, '');
  }

  if (lower.startsWith('http://') || lower.startsWith('https://')) {
    return MarkdownImageTarget(MarkdownImageKind.remote, s);
  }

  if (lower.startsWith('file:')) {
    final path = _fileUriToPath(s);
    if (path == null || path.isEmpty) return const MarkdownImageTarget(MarkdownImageKind.invalid, '');
    return MarkdownImageTarget(MarkdownImageKind.local, _normalizeLocalPath(path));
  }

  // Windows 盘符必须在 generic scheme 判断之前(否则 `c:` 会被当成 scheme)。
  if (_windowsAbs.hasMatch(s)) {
    return MarkdownImageTarget(MarkdownImageKind.local, _normalizeLocalPath(s));
  }

  if (_scheme.hasMatch(s)) {
    // 其它 scheme(ftp:、tel: 等)交给 NetworkImage,失败自然落占位。
    return MarkdownImageTarget(MarkdownImageKind.remote, s);
  }

  // POSIX 绝对路径、相对路径、`~/x` 都按本地处理;`~` 由 host 侧决定能否展开。
  return MarkdownImageTarget(MarkdownImageKind.local, _normalizeLocalPath(s));
}

/// `file:` URI → 文件系统路径;带 host 的 UNC 形式(`file://server/share`)返回
/// null —— host 的 containment 不会允许读取工作目录之外的共享。
String? _fileUriToPath(String raw) {
  try {
    final uri = Uri.parse(raw);
    if (uri.host.isNotEmpty && uri.host.toLowerCase() != 'localhost') return null;
    // 只有 `/C:/...` 这种形态才是 Windows 路径;`/home/...` 必须按 POSIX 解,
    // 否则 windows:true 会把它拼成 `home\...`。
    final windows = RegExp(r'^/[A-Za-z]:[\\/]').hasMatch(uri.path);
    return _percentDecodeOnce(uri.toFilePath(windows: windows));
  } catch (_) {
    // 手工兜底:`file:///C:/a/b.png` / `file:C:/a/b.png`
    final stripped = raw.substring(5).replaceFirst(RegExp(r'^//+'), '');
    if (stripped.isEmpty) return null;
    return _percentDecodeOnce(stripped);
  }
}

String _normalizeLocalPath(String path) {
  var p = _percentDecodeOnce(path.trim());
  // `\` → `/`:Node 的 path.resolve 两种都吃,正斜杠对两平台都更稳。
  p = p.replaceAll('\\', '/');
  return p;
}

/// 百分号解码恰好一次;malformed(`%zz`)保留原样而不是抛错。
String _percentDecodeOnce(String s) {
  if (!s.contains('%')) return s;
  try {
    return Uri.decodeFull(s);
  } catch (_) {
    return s;
  }
}
