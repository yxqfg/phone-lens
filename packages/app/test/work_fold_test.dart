// 折叠域修复轮 FB/FA 组单测（不起 socket，同 work_multi_device_test 配置）：
// - isTurnExpanded 最终规则（override ?? false，FA-01/FB-05）
// - _turnExpand 键命名空间 <sessionId>:<groupKey>（FA-02，audit S2-03）
// - 执行中合成组（FB-02/03：_liveTurn + loose 收集 → turnwrap）
// - durable 接管与答案提升回归（turn/start→tool→assistant→turn/end）
// - liveChangesSeq 传递（FB-04，V1 P10 懒拉链路）
// - 无 _liveTurn 降级平铺（FB-02 else 分支）
// - echo 顺序回归（lane-02：durable 先 echo 后，twin 去重）
import 'package:flutter_test/flutter_test.dart';

import 'package:lens_mate/features/work/work_store.dart';

void main() {
  final work = WorkStore.instance;

  tearDown(() {
    work.sendSinkForTest = null;
    work.detach();
  });

  Map<String, dynamic> userEvent(int seq, String text, String rpcId) => {
        'type': 'user/message',
        'seq': seq,
        'time': 1700000000000 + seq,
        'data': {
          'content': [
            {'type': 'text', 'text': text}
          ],
          'source': {'kind': 'user', 'rpcId': rpcId},
          'role': 'user',
          'id': rpcId,
        },
      };

  void ingest(int seq, String type, Map<String, dynamic> data) =>
      work.debugIngestEventForTest({'type': type, 'seq': seq, 'time': 1700000000000 + seq, 'data': data});

  void feedStreamStart(String sessionId, int turn) => work.feedFrameForTest({
        'type': 'stream_frame',
        'sessionId': sessionId,
        // mock host 形状（bridge.ts:1535）：start 帧带 turn
        'frame': {'type': 'start', 'attemptId': 'm', 'revision': 1, 'turn': turn, 'step': 1},
      });

  List<WorkItem> turnWraps() => work.items.value.where((r) => r.kind == 'turnGroup').toList();

  test('① isTurnExpanded 最终规则：override ?? false——执行中/已完成一律默认折叠', () {
    work.sendSinkForTest = (_) {};
    work.subscribe('T1');
    final open = WorkTurnGroup(key: 't1', startSeq: -1, turn: 1); // endReason null
    final closed = WorkTurnGroup(key: 't2', startSeq: 0, turn: 2)..endReason = 'completed';
    expect(work.isTurnExpanded(open), isFalse, reason: '执行中组默认折叠（靠折叠头实时计数）');
    expect(work.isTurnExpanded(closed), isFalse, reason: '已完成组默认折叠（旧「最新 closed 展开」规则已删）');
    work.setTurnExpanded('t1', true);
    expect(work.isTurnExpanded(open), isTrue, reason: '用户点击 override 存活');
    work.setTurnExpanded('t2', false);
    expect(work.isTurnExpanded(closed), isFalse);
  });

  test('② 键命名空间：A 会话写 t1 override → B 会话的 t1 保持折叠；detach 全清', () {
    work.sendSinkForTest = (_) {};
    work.subscribe('A');
    work.setTurnExpanded('t1', true);
    expect(work.isTurnExpanded(WorkTurnGroup(key: 't1', startSeq: 0, turn: 1)), isTrue);
    work.subscribe('B');
    expect(work.isTurnExpanded(WorkTurnGroup(key: 't1', startSeq: 0, turn: 1)), isFalse,
        reason: 'A 的 override 不得串进 B（audit S2-03：键已升级 <sessionId>:<groupKey>）');
    work.detach();
    work.subscribe('A');
    expect(work.isTurnExpanded(WorkTurnGroup(key: 't1', startSeq: 0, turn: 1)), isFalse,
        reason: 'detach 重置一切内存态，兼作旧裸键清扫');
  });

  test('③ 合成组：stream start 记录 liveTurn + echo tool/call → turnwrap 行、无顶层平铺', () {
    work.sendSinkForTest = (_) {};
    work.subscribe('S');
    feedStreamStart('S', 2); // durable turn/start 在分页窗口外——只有流帧
    work.debugIngestEventForTest({
      'type': 'tool/call',
      'seq': -1, // live echo
      'data': {'callId': 'c1', 'name': 'read', 'arguments': '{"path":"a.txt"}'},
    });
    final wraps = turnWraps();
    expect(wraps, hasLength(1), reason: 'loose 行装进合成组，产出 turnwrap 行');
    final g = wraps.single.group!;
    expect(g.key, 't2', reason: '合成键与 durable turn/start 同源——override 跨形态延续');
    expect(g.turn, 2);
    expect(g.startSeq, -1);
    expect(g.endReason, isNull, reason: '合成组不调 closeGroup——仍是执行中');
    expect(g.toolRows, hasLength(1));
    expect(g.toolRows.single.toolName, 'read');
    expect(work.items.value.where((r) => r.kind == 'tool'), isEmpty, reason: '无顶层平铺 tool 行');
    expect(work.items.value.where((r) => r.kind == 'user'), isEmpty);
  });

  test('④ durable 接管：turn/start→tool→assistant×2→turn/end → endReason 正确 + 答案提升', () {
    work.sendSinkForTest = (_) {};
    work.subscribe('S');
    ingest(1, 'turn/start', {'turn': 1});
    ingest(2, 'tool/call', {'callId': 'c1', 'name': 'read', 'arguments': '{"path":"a.txt"}'});
    ingest(3, 'assistant/message', {
      'message': {'role': 'assistant', 'content': [
        {'type': 'text', 'text': '中间叙述'}
      ]}
    });
    ingest(4, 'assistant/message', {
      'message': {'role': 'assistant', 'content': [
        {'type': 'text', 'text': '最终答案'}
      ]}
    });
    ingest(5, 'turn/end', {'turn': 1, 'reason': {'kind': 'completed'}});
    final wraps = turnWraps();
    expect(wraps, hasLength(1));
    final g = wraps.single.group!;
    expect(g.key, 't1');
    expect(g.endReason, 'completed');
    expect(g.endTime, 1700000000005);
    expect(g.toolRows, hasLength(1));
    expect(g.notes, isEmpty, reason: '两条纯文本正文都属于回答，全部提升到组外');
    final assistantRows = work.items.value
        .where((r) => r.kind == 'assistant')
        .map((r) => r.text)
        .toList();
    expect(assistantRows, ['中间叙述', '最终答案'], reason: '多条无 tool-call 正文按事件序全部提升');
    final last = work.items.value.last;
    expect(last.kind, 'assistant');
    expect(last.text, '最终答案', reason: '答案气泡在组外折叠不吞答案');
  });

  test('⑤ current==null 期间 workspace/changes(seq=6) → 合成组 changesSeq==6', () {
    work.sendSinkForTest = (_) {};
    work.subscribe('S');
    feedStreamStart('S', 3);
    ingest(6, 'workspace/changes', {});
    final wraps = turnWraps();
    expect(wraps, hasLength(1));
    expect(wraps.single.group!.changesSeq, 6, reason: '合成组挂 liveChangesSeq（_FileEditsCard 懒拉依赖，缺则折叠头缺 +X -Y）');
  });

  test('⑥ 无 _liveTurn（快照-only 视图）：孤儿行降级平铺 notes 先 tools 后', () {
    work.sendSinkForTest = (_) {};
    work.subscribe('S'); // 不喂 stream start——无 live-turn 标记
    ingest(5, 'tool/call', {'callId': 'c1', 'name': 'grep', 'arguments': '{"pattern":"x"}'});
    ingest(7, 'assistant/message', {
      'message': {'role': 'assistant', 'content': [
        {'type': 'text', 'text': '孤儿叙述'}
      ]}
    });
    expect(turnWraps(), isEmpty, reason: '无 live-turn 标记不得合成组');
    expect(work.items.value.map((r) => r.kind).toList(), ['assistant', 'tool'],
        reason: '降级平铺：叙述先于工具明细的可读性布局，非事件时间序');
    expect(work.items.value.first.text, '孤儿叙述');
    expect(work.items.value.last.toolName, 'grep');
  });

  test('⑦ echo 顺序回归（lane-02）：durable 先 echo 后，durable twin 落地后去重', () {
    work.sendSinkForTest = (_) {};
    work.subscribe('S');
    work.debugIngestEventForTest(userEvent(0, '你好', 'r0'));
    ingest(1, 'turn/start', {'turn': 1});
    work.debugIngestEventForTest({
      'type': 'tool/call',
      'seq': -1, // echo 先到（durable 尚未落地）
      'data': {'callId': 'c1', 'name': 'read', 'arguments': '{}'},
    });
    var g = turnWraps().single.group!;
    expect(g.toolRows.single.seq, -1, reason: 'echo 折进 open 组（durable 先 echo 后的尾部语义未破坏）');
    // durable twin 落地：去重逻辑（toolRows.containsKey）必须仍然生效
    ingest(2, 'tool/call', {'callId': 'c1', 'name': 'read', 'arguments': '{}'});
    g = turnWraps().single.group!; // refold 重建组——重新取引用
    expect(g.toolRows, hasLength(1), reason: 'durable twin 折叠后 echo 双胞胎被去重，不重复渲染');
    expect(g.toolRows.single.seq, 2);
  });

  test('⑧ Finding-1 回归：pass 内 loose 行 + durable turn/start（无 turn/end）→ loose 行仍可见', () {
    work.sendSinkForTest = (_) {};
    work.subscribe('S');
    // 上一 turn 的尾部行：其 start/end 均在分页窗口外，先折叠成 loose
    ingest(8, 'tool/call', {'callId': 'c9', 'name': 'grep', 'arguments': '{}', 'turn': 1});
    // 随后本 turn 的 durable turn/start 落地（end 未到 → 分支 1 wrapper）
    ingest(9, 'turn/start', {'turn': 2});
    final looseTools = work.items.value.where((r) => r.kind == 'tool').toList();
    expect(looseTools, hasLength(1), reason: '分支 1 必须先平铺 loose 行再 emit wrapper——不得丢 pass 内孤儿行');
    expect(looseTools.single.toolName, 'grep');
    final wraps = turnWraps();
    expect(wraps, hasLength(1));
    expect(wraps.single.group!.key, 't2', reason: '当前 open 组照常 wrapper 化');
    expect(work.items.value.indexOf(looseTools.single) < work.items.value.indexOf(wraps.single), isTrue,
        reason: 'loose 行（旧行）平铺在 wrapper 之前');
  });

  test('⑨ Finding-2 回归：合成组按行内 turn 分流——上一 turn 尾部行降级平铺，不挂错组头', () {
    work.sendSinkForTest = (_) {};
    work.subscribe('S');
    // 上一 turn 尾部 tool 行（turn:1，start/end 均在窗口外）
    ingest(8, 'tool/call', {'callId': 'c9', 'name': 'grep', 'arguments': '{}', 'turn': 1});
    // stream start 记录下一 turn（→ 合成组 t2）
    feedStreamStart('S', 2);
    // 当前 live turn 的 echo 行（无 turn 标记 → 跟随 live 窗口进组）
    work.debugIngestEventForTest({
      'type': 'tool/call',
      'seq': -1,
      'data': {'callId': 'c1', 'name': 'read', 'arguments': '{}'},
    });
    final wraps = turnWraps();
    expect(wraps, hasLength(1));
    final g = wraps.single.group!;
    expect(g.key, 't2');
    expect(g.toolRows.map((t) => t.toolName).toList(), ['read'],
        reason: 'turn 号不符的上一 turn 行不得挂进当前合成组');
    final flatTools = work.items.value.where((r) => r.kind == 'tool').toList();
    expect(flatTools.map((t) => t.toolName).toList(), ['grep'], reason: '上一 turn 尾部行降级平铺而非丢失/错挂');
    expect(work.items.value.indexOf(flatTools.single) < work.items.value.indexOf(wraps.single), isTrue,
        reason: 'stray 行平铺在合成组 wrapper 之前');
  });
}
