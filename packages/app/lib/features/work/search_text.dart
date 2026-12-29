/// Pure text helpers for the session-list content-search results.
///
/// dsh 0.4.0 `searchStream` emits exact UTF-16 highlight ranges inside a
/// bounded snippet (plus the semantic field the excerpt came from). Legacy
/// hosts only return `snippet` + the query, so the caller falls back to
/// query-derived ranges. The mapping here mirrors the desktop sidebar's
/// `SearchResultItem`: whitespace collapses to one space, tool-call JSON
/// escapes (`\n`, `\"`, `\uXXXX`, …) decode to the characters they stand for,
/// highlight offsets are mapped through the same table, and a long lead before
/// the leading match is trimmed to 16 chars with a leading ellipsis so the
/// match stays visible in the two-line excerpt.
library;

/// Half-open UTF-16 code-unit range `[start, end)`.
class WorkSearchRange {
  const WorkSearchRange(this.start, this.end);
  final int start;
  final int end;
}

/// Display-ready excerpt: alternating plain / highlighted segments.
class WorkSearchExcerpt {
  const WorkSearchExcerpt(this.segments);

  /// `(text, highlighted)` in display order.
  final List<(String, bool)> segments;

  String get plainText => segments.map((s) => s.$1).join();
  bool get hasHighlight => segments.any((s) => s.$2);
}

/// Non-word characters allowed between two adjacent phrase terms (same as the
/// desktop SearchResultItem's PHRASE_GAP).
const int _kPhraseGap = 3;

/// Characters kept before the leading match when the excerpt starts earlier.
const int _kSnippetLeadChars = 16;

/// Case-insensitive literal term ranges of [text] for [query] (quotes ignored,
/// whitespace-separated terms, overlaps merged). Used to mark titles / paths,
/// mirroring desktop `queryRanges`. A lowercasing that changes length disables
/// marking (offsets would shift).
List<WorkSearchRange> workSearchQueryRanges(String text, String query) {
  if (text.isEmpty || query.trim().isEmpty) return const [];
  final lower = text.toLowerCase();
  if (lower.length != text.length) return const [];
  final found = <WorkSearchRange>[];
  final cleaned = query.replaceAll('"', ' ').toLowerCase();
  for (final term in cleaned.split(RegExp(r'\s+', unicode: true))) {
    if (term.isEmpty) continue;
    var at = 0;
    while (at < lower.length) {
      final idx = lower.indexOf(term, at);
      if (idx < 0) break;
      found.add(WorkSearchRange(idx, idx + term.length));
      at = idx + 1;
    }
  }
  return _mergeRanges(found);
}

/// Build the excerpt for one content hit.
///
/// [hostRanges] are the host's exact ranges inside [snippet]; pass an empty
/// list on legacy hosts to derive ranges from [query] (or when [query] is
/// empty to just normalize whitespace). [field] decides whether tool-call JSON
/// escapes decode (`tool-call` stores JSON arguments).
WorkSearchExcerpt buildWorkSearchExcerpt(
  String snippet,
  String? field,
  List<WorkSearchRange> hostRanges, {
  String query = '',
}) {
  if (snippet.isEmpty) return const WorkSearchExcerpt([]);
  var raw = <WorkSearchRange>[];
  for (final r in hostRanges) {
    if (r.start >= 0 && r.end > r.start && r.end <= snippet.length) {
      raw.add(r);
    }
  }
  raw = _mergeRanges(raw);
  if (raw.isEmpty && query.trim().isNotEmpty) {
    raw = workSearchQueryRanges(snippet, query);
  }
  final shown = _readableFor(snippet, field);
  final mapped = <WorkSearchRange>[];
  for (final r in raw) {
    if (r.start < 0 || r.end >= shown.from.length) continue;
    final start = shown.from[r.start];
    final end = shown.to[r.end];
    if (end > start) mapped.add(WorkSearchRange(start, end));
  }
  final ranges = _mergeRanges(mapped);
  final first = _leadingMatch(shown.text, ranges);
  var cursor = first > _kSnippetLeadChars ? first - _kSnippetLeadChars : 0;
  if (cursor > 0) {
    // Start on a whole code point: a surrogate pair split moves back one unit.
    final unit = shown.text.codeUnitAt(cursor);
    if (unit >= 0xDC00 && unit <= 0xDFFF) cursor -= 1;
  }
  final segments = <(String, bool)>[];
  if (cursor > 0) segments.add(('…', false));
  for (final r in ranges) {
    if (r.start < cursor || r.end <= r.start) continue;
    if (r.start > cursor) {
      segments.add((shown.text.substring(cursor, r.start), false));
    }
    segments.add((shown.text.substring(r.start, r.end), true));
    cursor = r.end;
  }
  if (cursor < shown.text.length) {
    segments.add((shown.text.substring(cursor), false));
  }
  return WorkSearchExcerpt(segments);
}

List<WorkSearchRange> _mergeRanges(List<WorkSearchRange> input) {
  if (input.isEmpty) return const [];
  final sorted = [...input];
  sorted.sort((a, b) {
    final byStart = a.start.compareTo(b.start);
    return byStart != 0 ? byStart : b.end.compareTo(a.end);
  });
  final merged = <WorkSearchRange>[];
  for (final r in sorted) {
    if (r.end <= r.start) continue;
    if (merged.isNotEmpty && r.start <= merged.last.end) {
      final last = merged.removeLast();
      merged.add(WorkSearchRange(last.start, r.end > last.end ? r.end : last.end));
    } else {
      merged.add(r);
    }
  }
  return merged;
}

class _Readable {
  _Readable(this.text, this.from, this.to);
  final String text;
  final List<int> from;
  final List<int> to;
}

const Map<String, String> _jsonEscapes = {
  '"': '"',
  '\\': '\\',
  '/': '/',
};

String _displayedUnit(String source) {
  if (source.startsWith('\\u')) {
    final code = int.tryParse(source.substring(2), radix: 16);
    if (code != null) return String.fromCharCode(code);
  }
  if (source.length == 2 && source.startsWith('\\')) {
    final escaped = _jsonEscapes[source[1]];
    if (escaped != null) return escaped;
  }
  return ' ';
}

_Readable _readableFor(String text, String? field) {
  final toolCall = field == 'tool-call';
  final pattern = toolCall
      ? RegExp(r'(?:\s|\\[nrt])+|\\(?:u[0-9a-fA-F]{4}|["\\/])', unicode: true)
      : RegExp(r'\s+', unicode: true);
  final shown = StringBuffer();
  final from = <int>[];
  final to = <int>[];
  var cursor = 0;
  void copy(int until) {
    for (; cursor < until; cursor++) {
      from.add(shown.length);
      to.add(shown.length);
      shown.write(text[cursor]);
    }
  }

  for (final match in pattern.allMatches(text)) {
    copy(match.start);
    final source = match.group(0)!;
    final start = shown.length;
    shown.write(_displayedUnit(source));
    from.add(start);
    to.add(start);
    for (var i = 1; i < source.length; i++) {
      from.add(start);
      to.add(shown.length);
    }
    cursor = match.end;
  }
  copy(text.length);
  from.add(shown.length);
  to.add(shown.length);
  return _Readable(shown.toString(), from, to);
}

bool _isNonWord(String text) {
  for (final r in text.runes) {
    if (r == 0x5F) return false; // _
    if (r >= 0x30 && r <= 0x39) return false; // 0-9
    if (r >= 0x41 && r <= 0x5A) return false; // A-Z
    if (r >= 0x61 && r <= 0x7A) return false; // a-z
    if (r >= 0x00C0 && r <= 0x024F) return false; // Latin-1 / extended
    if (r >= 0x4E00 && r <= 0x9FFF) return false; // CJK
  }
  return true;
}

/// Start of the longest run of marks that touch or sit at most
/// [_kPhraseGap] non-word characters apart, so the excerpt opens on the matched
/// phrase rather than an earlier stray occurrence of one term.
int _leadingMatch(String text, List<WorkSearchRange> ranges) {
  if (ranges.isEmpty) return 0;
  var bestStart = ranges.first.start;
  var bestLen = 0;
  var runStart = bestStart;
  var runLen = 0;
  var prevEnd = -1;
  for (final r in ranges) {
    final joins =
        prevEnd >= 0 &&
        r.start - prevEnd <= _kPhraseGap &&
        _isNonWord(text.substring(prevEnd, r.start));
    if (joins) {
      runLen += r.end - r.start;
    } else {
      runStart = r.start;
      runLen = r.end - r.start;
    }
    if (runLen > bestLen) {
      bestStart = runStart;
      bestLen = runLen;
    }
    prevEnd = r.end;
  }
  return bestStart;
}
