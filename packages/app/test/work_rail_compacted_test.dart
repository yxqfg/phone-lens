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

WorkItem _compact(String key, {int? seq, String? name, String? text, String? kind}) => WorkItem(
      key: key,
      kind: 'command',
      text: '/compact',
      seq: seq,
      commandName: name,
      commandKind: kind,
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

    test('commandKind=="error" 的失败 /compact 不命中（不是压缩边界）', () {
      expect(
        workRailIsCompactionRow(
          _compact('c5', name: 'compact', kind: 'error', text: 'Usage: /compact'),
        ),
        isFalse,
        reason: '失败 compact 未压缩任何历史,不能裁掉压缩前的刻度',
      );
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

  group('裁剪后接入轮次列表(workRounds)', () {
    test('压缩前的回合不再产生轮次,压缩后的 user 行各自成轮', () {
      final items = [
        _user('u1', seq: 1),
        _assistant('a1', seq: 2),
        _compact('c1', seq: 3, name: 'compact'),
        _assistant('a2', seq: 4),
        _user('u3', seq: 5),
      ];

      final before = workRounds(items);
      // u1 + u3 = 2 轮；这是关掉子设置时的全量基线
      expect(before, hasLength(2), reason: '关掉子设置时的基线：全量轮次');
      expect(before.first.key, 'u1');
      expect(before.first.seq, 1);
      expect(before.first.itemIndex, 0);

      final start = workRailCompactedStartIndex(items);
      expect(start, 2, reason: '压缩标记行下标');
      final after = workRounds(items, skipCompacted: true);
      // 压缩后的 user 行只有 u3；压缩前的 u1 不再进轮次列表
      expect(after, hasLength(1), reason: '压缩前的回合不再出现在轮次列表');
      expect(after.single.key, 'u3', reason: '首轮锚行是压缩后的第一个 user 行');
      expect(after.single.itemIndex, 4, reason: 'itemIndex 是全量 items 下标(跳转寻址用)');
      expect(after.any((r) => r.key == 'u1' || r.key == 'a1'), isFalse,
          reason: '压缩前的行不再出现在轮次序列里');
    });

    test('压缩标记后没有 user 行 → 空结果回退 turnGroup 行', () {
      final items = [
        _user('u1', seq: 1),
        _compact('c1', seq: 2, name: 'compact'),
        WorkItem(key: 'w2', kind: 'turnGroup', seq: 3),
      ];
      final rounds = workRounds(items, skipCompacted: true);
      expect(rounds, hasLength(1), reason: '无 user 行时回退 turnGroup');
      expect(rounds.single.key, 'w2');
      expect(rounds.single.itemIndex, 2);
    });

    test('连发用户消息各自成轮(不再合并);空文本轮次保留由 UI 显示「（空消息）」', () {
      final items = [
        _user('u1', seq: 1),
        _user('u2', seq: 2),
        WorkItem(key: 'u3', kind: 'user', seq: 3),
      ];
      final rounds = workRounds(items);
      expect(rounds.map((r) => r.key), ['u1', 'u2', 'u3'],
          reason: 'A1:每条 user 行都是一轮(旧刻度版的连发合并规则已删除)');
      expect(rounds.last.text, isEmpty);
    });
  });
}
