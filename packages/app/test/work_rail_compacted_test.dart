import 'package:flutter_test/flutter_test.dart';
import 'package:lens_mate/features/work/work_screen.dart';
import 'package:lens_mate/features/work/work_store.dart';

/// 定位条「压缩前历史不进刻度」的纯函数契约（需求：避免定位条随反复
/// /compact 无限增长）。这里只测下标定位与行识别，不涉及滚动几何——
/// 那条链由 work_rail_side_test / work_fold_anchor_test 覆盖。
WorkItem _user(String key, {int? seq}) =>
    WorkItem(key: key, kind: 'user', text: 'u:$key', seq: seq);

WorkItem _assistant(String key, {int? seq}) =>
    WorkItem(key: key, kind: 'assistant', text: 'a:$key', seq: seq);

WorkItem _compact(String key, {int? seq, String? name, String? text}) => WorkItem(
      key: key,
      kind: 'command',
      text: '/compact',
      seq: seq,
      commandName: name,
      commandText: text,
    );

void main() {
  group('workRailIsCompactionRow', () {
    test('commandName=="compact" → 命中（host 正常 run/done 路径）', () {
      expect(workRailIsCompactionRow(_compact('c1', name: 'compact')), isTrue);
    });

    test('commandName 缺失但带「已压缩对话」兜底文案 → 命中（done-without-run）', () {
      expect(
        workRailIsCompactionRow(_compact('c2', text: '已压缩对话 · 12 条')),
        isTrue,
      );
    });

    test('普通命令行不命中', () {
      expect(
        workRailIsCompactionRow(_compact('c3', name: 'model', text: '已切换到 X')),
        isFalse,
      );
    });

    test('非 command 行即使文本含关键词也不命中（防正文误伤）', () {
      final it = WorkItem(key: 'u1', kind: 'user', text: '刚才已压缩对话了吗');
      expect(workRailIsCompactionRow(it), isFalse);
    });

    test('commandText 为 null 不抛', () {
      expect(workRailIsCompactionRow(_compact('c4')), isFalse);
    });
  });

  group('workRailCompactedStartIndex', () {
    test('无压缩行 → 0（全量照旧，老行为不变）', () {
      final items = [_user('u1'), _assistant('a1'), _user('u2')];
      expect(workRailCompactedStartIndex(items), 0);
    });

    test('空列表 → 0', () {
      expect(workRailCompactedStartIndex(const <WorkItem>[]), 0);
    });

    test('一次压缩 → 返回该行下标（含该行起算）', () {
      final items = [
        _user('u1'),
        _assistant('a1'),
        _compact('c1', seq: 10, name: 'compact'),
        _user('u2'),
      ];
      expect(workRailCompactedStartIndex(items), 2);
    });

    test('多次压缩 → 取最后一个（只保留最新一轮之后的刻度）', () {
      final items = [
        _user('u1'),
        _compact('c1', seq: 5, name: 'compact'),
        _user('u2'),
        _compact('c2', seq: 9, name: 'compact'),
        _user('u3'),
      ];
      expect(workRailCompactedStartIndex(items), 3);
    });

    test('压缩行是最后一行 → 返回末位（裁剪后仅剩压缩标记本身）', () {
      final items = [_user('u1'), _compact('c1', seq: 7, name: 'compact')];
      expect(workRailCompactedStartIndex(items), 1);
    });
  });

  group('裁剪后接入刻度归组', () {
    test('压缩前的回合不再产生刻度，压缩后的回合各自成颗', () {
      final items = [
        _user('u1', seq: 1),
        _assistant('a1', seq: 2),
        _compact('c1', seq: 3, name: 'compact'),
        _assistant('a2', seq: 4),
        _user('u3', seq: 5),
      ];
      double heightOf(String key) => 10;

      final before = workRailTurnGroups(items, '', heightOf);
      // u1(含 a1) + c1(含 a2) + u3 = 3 颗；这是关掉子设置时的全量基线
      expect(before.length, 3, reason: '关掉子设置时的基线：全量归组');
      expect(before.first.$2, 'u1');

      final start = workRailCompactedStartIndex(items);
      expect(start, 2, reason: '压缩标记行下标');
      final after = workRailTurnGroups(items.sublist(start), '', heightOf);
      // c1(含 a2) + u3；压缩前的 u1/a1 不再占刻度
      expect(after.length, 2, reason: '压缩标记 + 压缩后的新回合');
      expect(after.first.$2, 'c1', reason: '首颗锚行是压缩标记本身');
      expect(after.first.$1, 20, reason: '压缩标记 + a2 的高度都计入该颗');
      expect(after.any((g) => g.$2 == 'u1' || g.$2 == 'a1'), isFalse,
          reason: '压缩前的行不再出现在刻度序列里');
    });

    test('压缩在同一回合内不重复切颗（连续命令合并且不丢流式高度）', () {
      final items = [
        _user('u1', seq: 1),
        _compact('c1', seq: 2, name: 'compact'),
      ];
      double heightOf(String key) => 10;
      final start = workRailCompactedStartIndex(items);
      final groups = workRailTurnGroups(items.sublist(start), 'streaming text', heightOf);
      expect(groups.length, 1, reason: '压缩行与其后的流式行合并为一颗');
      expect(groups.first.$1, 20, reason: '压缩行 + 流式行高度都计入');
    });
  });
}
