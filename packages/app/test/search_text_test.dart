// search_text.dart 纯函数单测:host highlights 映射、空白折叠、tool-call JSON
// 转义解码、旧 host 查询词回退、前导裁剪(对齐桌面 SearchResultItem)。
import 'package:flutter_test/flutter_test.dart';
import 'package:lens_mate/features/work/search_text.dart';

void main() {
  group('workSearchQueryRanges', () {
    test('忽略大小写、多词、引号与重叠', () {
      final ranges = workSearchQueryRanges('Login login LOGIN', '"login"');
      expect(
        ranges.map((r) => [r.start, r.end]).toList(),
        [
          [0, 5],
          [6, 11],
          [12, 17],
        ],
      );
      final overlap = workSearchQueryRanges('aaaa', 'aa');
      expect(
        overlap.map((r) => [r.start, r.end]).toList(),
        [
          [0, 4],
        ],
      );
    });

    test('空查询/空文本返回空', () {
      expect(workSearchQueryRanges('', 'x'), isEmpty);
      expect(workSearchQueryRanges('abc', '  '), isEmpty);
    });
  });

  group('buildWorkSearchExcerpt', () {
    test('host highlights 按空白折叠后的偏移映射', () {
      // 原始 'a   bc':三个空格折叠成一个空格;c 在原始索引 5 → 显示索引 3..4
      final ex = buildWorkSearchExcerpt(
        'a   bc',
        'response',
        [const WorkSearchRange(5, 6)],
      );
      expect(ex.plainText, 'a bc');
      expect(
        ex.segments.where((s) => s.$2).map((s) => s.$1).toList(),
        ['c'],
      );
      expect(ex.hasHighlight, isTrue);
    });

    test('tool-call 字段解码 JSON 转义并把高亮映射到解码后的字符', () {
      final raw = r'{"q":"\u4f60\u597d"}';
      final ex = buildWorkSearchExcerpt(
        raw,
        'tool-call',
        [const WorkSearchRange(6, 12), const WorkSearchRange(12, 18)],
      );
      expect(ex.plainText, '{"q":"你好"}');
      // 相邻/重叠的映射范围合并成一段连续高亮(与桌面 mark 渲染等价)
      expect(
        ex.segments.where((s) => s.$2).map((s) => s.$1).toList(),
        ['你好'],
      );
    });

    test('非 tool-call 字段不解码反斜杠转义', () {
      final ex = buildWorkSearchExcerpt(
        r'a\nb',
        'response',
        const [],
      );
      expect(ex.plainText, r'a\nb');
    });

    test('旧 host 无 highlights 时按查询词回退子串高亮', () {
      final ex = buildWorkSearchExcerpt(
        '修复登录页的空指针崩溃',
        'response',
        const [],
        query: '登录',
      );
      expect(ex.plainText, '修复登录页的空指针崩溃');
      expect(
        ex.segments.where((s) => s.$2).map((s) => s.$1).toList(),
        ['登录'],
      );
    });

    test('命中在长前缀末尾时裁剪前导并保持高亮可见', () {
      final raw = '${'x' * 120}needle';
      final ex = buildWorkSearchExcerpt(
        raw,
        'response',
        [const WorkSearchRange(120, 126)],
      );
      expect(ex.plainText, '…${'x' * 16}needle');
      expect(ex.segments.last, ('needle', true));
      expect(ex.segments.first, ('…', false));
    });

    test('空 snippet 返回空段;无 range/query 时只归一化空白', () {
      expect(buildWorkSearchExcerpt('', null, const []).segments, isEmpty);
      final ex = buildWorkSearchExcerpt('a  b\nc', null, const []);
      expect(ex.plainText, 'a b c');
      expect(ex.hasHighlight, isFalse);
    });
  });
}
