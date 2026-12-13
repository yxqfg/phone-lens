// 2026-12-07 偶发「冷会话尾部多出一串 (result) 工具行」回归。
// 复现口径:会话 A 跑过工具(durable 已推、tool/call 回声被剪)后切到一个
// 没有工具调用的会话 B —— A 残留的 tool/result 回声不能被 B 折叠。
// 两个修复点各测一条:
// · refold 只吃当前订阅会话的回声(跨会话隔离);
// · durable 结果落盘后,配对的 result 回声被剪枝(不再跨会话残留);
//   同时 durable call 已落盘、结果未落盘时绝不能剪(结果文本会丢)。
import 'package:flutter_test/flutter_test.dart';

import 'package:lens_mate/features/work/work_store.dart';

void main() {
  final work = WorkStore.instance;

  tearDown(() {
    work.sendSinkForTest = null;
    work.detach();
  });

  Map<String, dynamic> event(int seq, String type, Map<String, dynamic> data) =>
      {'type': type, 'seq': seq, 'time': 1700000000000 + seq, 'data': data};

  void ingest(int seq, String type, Map<String, dynamic> data) =>
      work.debugIngestEventForTest(event(seq, type, data));

  /// 宿主 tools/*-execute 转发出来的 live 结果回声(seq=-1)。
  void resultEcho(String sid, String callId, String text) =>
      work.feedFrameForTest({
        'type': 'session_event',
        'sessionId': sid,
        'event': {
          'type': 'tool/result',
          'seq': -1,
          'time': 1700000000000,
          'data': {
            'callId': callId,
            'message': {
              'role': 'tool',
              'source': {'kind': 'tool', 'callId': callId},
              'toolCallId': callId,
              'content': [
                {'type': 'text', 'text': text},
              ],
              'isError': false,
            },
          },
        },
      });

  /// 宿主 bridge.ts 转发的 live agent/error 帧(seq=-1,data.turn = 所属
  /// 回合;不是 durable 事件,journal 里没有双胞胎)。
  void errorEcho(String sid, int? turn, String text) =>
      work.feedFrameForTest({
        'type': 'session_event',
        'sessionId': sid,
        'event': {
          'type': 'agent/error',
          'seq': -1,
          'time': 1700000000000,
          'data': {'turn': turn, 'step': 1, 'error': text},
        },
      });

  Map<String, dynamic> durableResultData(
    String callId,
    String text, {
    bool isError = false,
  }) => {
    'callId': callId,
    'message': {
      'role': 'tool',
      'source': {'kind': 'tool', 'callId': callId},
      'toolCallId': callId,
      'content': [
        {'type': 'text', 'text': text},
      ],
      'isError': isError,
    },
  };

  List<WorkItem> orphanResults() => [
    for (final r in work.items.value)
      if (r.toolName == '(result)') r,
  ];

  /// 工具行可能平铺(items 顶层)也可能在回合组的 toolRows 里,两处都找。
  WorkItem toolRowOf(String callId) {
    for (final r in work.items.value) {
      if (r.kind == 'tool' && r.callId == callId) return r;
      final g = r.group;
      if (g != null) {
        for (final t in g.toolRows) {
          if (t.callId == callId) return t;
        }
      }
    }
    throw StateError('tool row not found: $callId');
  }

  /// items 顶层的 agent/error 行——它们会平铺在时间线尾部(输入框上方)。
  List<WorkItem> topLevelErrors() => [
        for (final r in work.items.value)
          if (r.kind == 'tool' && r.toolName == '错误') r,
      ];

  WorkTurnGroup? turnGroupOf(int turn) {
    for (final r in work.items.value) {
      final g = r.group;
      if (r.kind == 'turnGroup' && g != null && g.turn == turn) return g;
    }
    return null;
  }

  test('跨会话残留的 tool/result 回声不得漏进当前会话', () {
    work.sendSinkForTest = (_) {};
    // 会话 A:调用已落 durable,结果只在 live 回声里(配对上,不产生孤儿行)
    work.subscribe('A');
    ingest(1, 'turn/start', {'turn': 1});
    ingest(2, 'tool/call', {
      'turn': 1,
      'step': 1,
      'callId': 'cA',
      'name': 'read',
      'arguments': '{}',
    });
    resultEcho('A', 'cA', '结果A');
    expect(orphanResults(), isEmpty, reason: '同会话内回声应配对上调用行');

    // 切到会话 B:本地折叠态从零重建,没有 cA 的调用行
    work.subscribe('B');
    expect(work.subscribedId.value, 'B');
    // 任意 durable 事件触发一次 refold
    ingest(1, 'session/title', {'title': 'B'});

    expect(
      orphanResults(),
      isEmpty,
      reason: '上一个会话残留的 result 回声不能在新会话里落成 (result) 孤儿行',
    );
  });

  test('durable 调用已落盘、结果未落盘时,result 回声必须保留', () {
    work.sendSinkForTest = (_) {};
    work.subscribe('A');
    ingest(1, 'turn/start', {'turn': 1});
    ingest(2, 'tool/call', {
      'turn': 1,
      'step': 1,
      'callId': 'cA',
      'name': 'read',
      'arguments': '{}',
    });
    resultEcho('A', 'cA', '结果A');
    // 再触发一次 refold:重复折叠会重跑剪枝,不得把未落盘的结果回声删掉
    ingest(3, 'session/title', {'title': 'A'});

    final tool = toolRowOf('cA');
    expect(tool.resultText, '结果A', reason: 'durable 结果未到,回声是唯一来源');
    expect(tool.toolOk, isTrue);
  });

  test('durable 结果落盘后,配对回声被剪枝且结果以 durable 为准', () {
    work.sendSinkForTest = (_) {};
    work.subscribe('A');
    ingest(1, 'turn/start', {'turn': 1});
    ingest(2, 'tool/call', {
      'turn': 1,
      'step': 1,
      'callId': 'cA',
      'name': 'read',
      'arguments': '{}',
    });
    resultEcho('A', 'cA', '结果A');
    expect(work.debugPendingEchoCountForTest(), 1);

    ingest(3, 'tool/result', durableResultData('cA', '结果A(durable)'));

    expect(
      work.debugPendingEchoCountForTest(),
      0,
      reason: 'durable 结果落盘后,回声不再承担任何信息,应被剪掉',
    );
    final tool = toolRowOf('cA');
    expect(tool.resultText, '结果A(durable)');
    expect(orphanResults(), isEmpty);
  });

  test('旧回合的 agent/error 回声只折回自己的回合组，不平铺到时间线尾部', () {
    work.sendSinkForTest = (_) {};
    work.subscribe('A');
    // 真实链路:bridge.ts 以 seq:-1 只发一次 agent/error,带 data.turn。
    errorEcho('A', 1, '历史回合的错误');
    // 该回合的 durable 边界后来才折进来(分页窗口内只剩 start/end)。
    ingest(1, 'turn/start', {'turn': 1});
    ingest(2, 'turn/end', {'turn': 1, 'reason': {'kind': 'error'}});
    // 回合结束后 session_tail_done → 再 refold 一次(回声被重放)。
    ingest(3, 'session/title', {'title': 'A'});

    expect(
      topLevelErrors(),
      isEmpty,
      reason: '旧回合的错误明细不能平铺到时间线尾部(输入框上方)',
    );
    final g = turnGroupOf(1);
    expect(g, isNotNull, reason: 'turn=1 的回合组仍然存在');
    expect(g!.endReason, 'error');
    expect(
      g.notes.where((n) => n.toolName == '错误').length,
      1,
      reason: '错误行折回它自己的回合组内(收起态不可见、展开可见)',
    );
  });

  test('老 host 的 agent/error 不带 turn 时回合结束后仍可见', () {
    work.sendSinkForTest = (_) {};
    work.subscribe('A');
    // 旧 host 的 agent/error 不带 turn,无法归属回任何回合组。
    errorEcho('A', null, '旧宿主错误');
    ingest(1, 'turn/start', {'turn': 1});
    ingest(2, 'turn/end', {'turn': 1, 'reason': {'kind': 'error'}});

    final errors = topLevelErrors();
    expect(
      errors,
      hasLength(1),
      reason: '没有 turn 标记时保持旧行为(looseNotes 平铺),确保兼容不误丢',
    );
    expect(errors.single.text, '旧宿主错误');
  });
}
