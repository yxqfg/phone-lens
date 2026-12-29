// A1F-02：WorkStore.buildSessionGroups（work_store.dart 纯函数）分组语义
// 固化 R2 §1.5 推演 + 2026-11-21 用户裁决（裸 cwd 统一归"未分组"伪组置尾）。
// 不起 socket、不碰 notifier——直接调 static 纯函数（同 work_fold_test 的
// "零环境"思路）：
// ① registry 行播种 + 会话按 normPath(cwd) 折叠；命中 registry 的会话进同桶
// ② query 只过滤空组：不匹配消失 / 匹配保留
// ③ workspaces 置空 → 全部落单一"未分组"伪组（不再按 cwd basename 拆组）
// ④ 空 cwd（null / '' / '/'）同落未分组（repPath null，无 '+'）
// ⑤ normPath 撞键：registry 行后写覆盖（title/repPath 取最后一条），
//    会话仍合并进同桶——与 UI wsId 反查"不 break 取最后一个匹配"同口径
// ⑥ 未分组恒置尾：多目录裸会话合并单组，registry 组在前（真机截图场景）
import 'package:flutter_test/flutter_test.dart';

import 'package:lens_mate/features/work/work_store.dart';

WorkSessionRow sess(String id, {String? cwd, int updatedAt = 0}) =>
    WorkSessionRow(sessionId: id, cwd: cwd, updatedAt: updatedAt);

WorkWorkspaceRow ws(String id, String path, [String? title]) =>
    WorkWorkspaceRow(workspaceId: id, path: path, title: title);

void main() {
  test('① registry 播种 + 会话折叠：命中组内折叠，未命中的落未分组（置尾）', () {
    final groups = WorkStore.buildSessionGroups([
      // 反斜杠/大小写/尾斜杠都靠 normPath 折叠回同键（contract A1）
      sess('s1', cwd: 'C:\\work\\alpha\\', updatedAt: 300),
      sess('s2', cwd: 'C:/WORK/alpha', updatedAt: 200),
      sess('s3', cwd: 'D:/other/proj', updatedAt: 100), // 无 registry 命中 → 未分组
    ], [
      ws('ws-alpha', 'C:/work/alpha', 'Alpha 工作区'),
      ws('ws-beta', 'C:/work/beta', 'Beta 工作区'), // 无会话命中 → 零成员
    ]);

    expect(groups, hasLength(3));
    // 成员桶按最新成员 updatedAt 降序：alpha(300) 在前
    expect(groups[0].key, 'c:/work/alpha');
    expect(groups[0].title, 'Alpha 工作区');
    expect(groups[0].members.map((m) => m.sessionId), ['s1', 's2']);
    // 零成员 registry 组保留（成员桶在前、零成员桶随后），'+' 可达
    expect(groups[1].key, 'c:/work/beta');
    expect(groups[1].members, isEmpty);
    expect(groups[1].title, 'Beta 工作区');
    expect(groups[1].repPath, 'C:/work/beta');
    // 未命中 cwd 的会话统一落未分组伪组，恒置尾
    expect(groups[2].key, WorkStore.ungroupedGroupKey);
    expect(groups[2].title, '未分组');
    expect(groups[2].repPath, isNull);
    expect(groups[2].members.map((m) => m.sessionId), ['s3']);
  });

  test('② query 只过滤空组：不匹配消失 / 匹配保留', () {
    final workspaces = [
      ws('ws-alpha', 'C:/work/alpha', 'Alpha 工作区'),
      ws('ws-beta', 'C:/work/beta', 'Beta 工作区'),
    ];
    // query 命中 alpha（title 大小写不敏感）：alpha 空组保留，beta 消失
    final hit = WorkStore.buildSessionGroups(const [], workspaces, query: 'alpha');
    expect(hit.map((g) => g.key), ['c:/work/alpha']);
    expect(hit.single.members, isEmpty);
    // 全不匹配：空组全部消失
    final miss = WorkStore.buildSessionGroups(const [], workspaces, query: 'zzz');
    expect(miss, isEmpty);
  });

  test('③ workspaces 置空 → 全部落单一未分组伪组（不再按 cwd basename 拆组）', () {
    final groups = WorkStore.buildSessionGroups([
      sess('s1', cwd: 'C:/work/alpha', updatedAt: 300),
      sess('s2', cwd: 'D:/other/proj', updatedAt: 100),
    ], const []);

    expect(groups, hasLength(1));
    expect(groups[0].key, WorkStore.ungroupedGroupKey);
    expect(groups[0].title, '未分组');
    expect(groups[0].repPath, isNull); // 无单一 cwd → 无 '+'，成员 tile 显示目录副标题
    expect(groups[0].members.map((m) => m.sessionId), ['s1', 's2']);
  });

  test("④ 空 cwd（null/''/'/'）同落未分组（repPath null，无 '+'）", () {
    final groups = WorkStore.buildSessionGroups([
      sess('s1'), // cwd null
      sess('s2', cwd: ''), // 空串
      sess('s3', cwd: '/'), // normPath 剥尾后成空串 → 同落未分组
    ], const []);

    expect(groups, hasLength(1));
    expect(groups[0].key, WorkStore.ungroupedGroupKey);
    expect(groups[0].title, '未分组');
    expect(groups[0].repPath, isNull);
    expect(groups[0].members.map((m) => m.sessionId), ['s1', 's2', 's3']);
  });

  test('⑤ normPath 撞键：registry 行后写覆盖，会话合并进同桶', () {
    final groups = WorkStore.buildSessionGroups([
      sess('s1', cwd: 'C:/work/alpha/', updatedAt: 300),
    ], [
      ws('ws-a1', 'C:\\Work\\Alpha\\', '第一个标题'),
      ws('ws-a2', 'C:/work/alpha', '第二标题'),
    ]);

    expect(groups, hasLength(1));
    expect(groups[0].key, 'c:/work/alpha');
    // drafts[key] 逐条覆写 → 最后一条 registry 行胜出（title/repPath），
    // 与 UI 的 wsId 反查"不 break 取最后一个匹配"保持同一口径
    expect(groups[0].title, '第二标题');
    expect(groups[0].repPath, 'C:/work/alpha');
    expect(groups[0].members.map((m) => m.sessionId), ['s1']);
  });

  test('⑥ 未分组恒置尾：多目录裸会话合并单组，registry 组在前（真机截图场景）', () {
    final groups = WorkStore.buildSessionGroups([
      // 真机场景对齐：固体物理/笔记 2 会话 + 数学 1 会话（均未登记 registry）
      sess('n1', cwd: 'C:/Desktop/固体物理/笔记', updatedAt: 500),
      sess('n2', cwd: 'C:/Desktop/固体物理/笔记', updatedAt: 400),
      sess('m1', cwd: 'C:/Desktop/数学', updatedAt: 300),
      sess('r1', cwd: 'C:/work/alpha', updatedAt: 600),
    ], [
      ws('ws-alpha', 'C:/work/alpha', 'Alpha 工作区'),
    ]);

    // registry 成员组在前（600 最新），未分组（合并 3 会话）恒置尾
    expect(groups, hasLength(2));
    expect(groups[0].key, 'c:/work/alpha');
    expect(groups[0].members.map((m) => m.sessionId), ['r1']);
    expect(groups[1].key, WorkStore.ungroupedGroupKey);
    expect(groups[1].title, '未分组');
    // 三个不同目录的裸会话合并进同一组，按 updatedAt 降序
    expect(groups[1].members.map((m) => m.sessionId), ['n1', 'n2', 'm1']);
  });

  test('⑦ blank（新建未发言）会话不进任何分组：与桌面 sessionVisible 一致', () {
    final groups = WorkStore.buildSessionGroups([
      // 加号 create 后从未 turn/start 的暂存会话：cwd 命中 registry 也不渲染
      WorkSessionRow(sessionId: 'b1', cwd: 'C:/work/alpha', blank: true, updatedAt: 900),
      // 未命中 registry 的 blank：若不过滤会凭 cwd 凭空造出一个"未分组"组
      WorkSessionRow(sessionId: 'b2', cwd: 'D:/other/proj', blank: true, updatedAt: 800),
      sess('s1', cwd: 'C:/work/alpha', updatedAt: 300),
    ], [
      ws('ws-alpha', 'C:/work/alpha', 'Alpha 工作区'),
      ws('ws-beta', 'C:/work/beta', 'Beta 工作区'),
    ]);

    // 只剩 registry 两组：alpha 有成员在前，beta 零成员在后；未分组伪组不生成
    expect(groups.map((g) => g.key), ['c:/work/alpha', 'c:/work/beta']);
    expect(groups[0].members.map((m) => m.sessionId), ['s1']);
    expect(groups[1].members, isEmpty);
  });

  test('⑧ dsh 0.4+ workspaceId 优先于 cwd（多目录 workspace），对不上才回退 cwd', () {
    final groups = WorkStore.buildSessionGroups([
      // 归属 ws-alpha，但 cwd 是另一个目录（多目录 workspace 场景）
      WorkSessionRow(sessionId: 'a1', workspaceId: 'ws-alpha', cwd: 'D:/other/extra', updatedAt: 500),
      // workspaceId 对不上 registry → 回退 cwd 命中 ws-beta
      WorkSessionRow(sessionId: 'b1', workspaceId: 'ws-gone', cwd: 'C:/work/beta', updatedAt: 400),
      // 无 workspaceId（旧 host）→ 仍按 cwd 命中 ws-alpha
      sess('a2', cwd: 'C:/work/alpha', updatedAt: 300),
      // 无 workspaceId 且 cwd 也不命中 → 未分组
      sess('u1', cwd: 'D:/nowhere', updatedAt: 100),
    ], [
      ws('ws-alpha', 'C:/work/alpha', 'Alpha 工作区'),
      ws('ws-beta', 'C:/work/beta', 'Beta 工作区'),
    ]);

    expect(groups.map((g) => g.key), ['c:/work/alpha', 'c:/work/beta', WorkStore.ungroupedGroupKey]);
    expect(groups[0].members.map((m) => m.sessionId), ['a1', 'a2']);
    expect(groups[1].members.map((m) => m.sessionId), ['b1']);
    expect(groups[2].members.map((m) => m.sessionId), ['u1']);
  });
}
