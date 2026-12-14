// PTC 嵌套子调用概览单测（不起 socket，同 work_fold_test 配置）：
// - 新 host：root tool/call 的 data.ptcCount 注入 → 工具行显示次数
// - 旧 host：tool/ptc-dispatch-start 事件按 rootCallId 计数回填
// - 旧 host 子调用 echo（`:ptc:N`）跳过并剪枝，不落平铺工具行
// - live root result echo 的 data.ptcCount 回填到 root 工具行
import 'package:flutter_test/flutter_test.dart';

import 'package:lens_mate/features/work/work_store.dart';

void main() {
  final work = WorkStore.instance;

  tearDown(() {
    work.sendSinkForTest = null;
    work.detach();
  });

  void ingest(int seq, String type, Map<String, dynamic> data) =>
      work.debugIngestEventForTest({
        'type': type,
        'seq': seq,
        'time': 1700000000000 + seq,
        'data': data,
      });

  Map<String, dynamic> toolResultMessage(String callId) => {
        'role': 'tool',
        'toolCallId': callId,
        'source': {'kind': 'tool', 'callId': callId},
        'content': [
          {'type': 'text', 'text': 'done'}
        ],
      };

  Map<String, dynamic> assistantEvent(String text) => {
        'message': {
          'role': 'assistant',
          'content': [
            {'type': 'text', 'text': text}
          ],
        },
      };

  /// 顶层平铺工具行 + 回合组内工具行（折叠态工具行在 group.toolRows）。
  List<WorkItem> allToolRows() {
    final out = <WorkItem>[];
    for (final r in work.items.value) {
      if (r.kind == 'tool') out.add(r);
      if (r.kind == 'turnGroup' && r.group != null) {
        out.addAll(r.group!.toolRows.where((t) => t.kind == 'tool'));
      }
    }
    return out;
  }

  test('① 新 host durable：data.ptcCount=3 → root 工具行 ptcCount==3，仅 1 条工具行', () {
    work.sendSinkForTest = (_) {};
    work.subscribe('S');
    ingest(1, 'turn/start', {'turn': 1});
    ingest(2, 'tool/call', {
      'callId': 'call_R',
      'name': 'cua_run_code',
      'arguments': '{}',
      'ptcCount': 3,
    });
    ingest(3, 'tool/result', {
      'callId': 'call_R',
      'message': toolResultMessage('call_R'),
    });
    ingest(4, 'assistant/message', assistantEvent('最终答案'));
    ingest(5, 'turn/end', {
      'turn': 1,
      'reason': {'kind': 'completed'},
    });
    final tools = allToolRows();
    expect(tools, hasLength(1), reason: '只有 root 工具行，无平铺子调用行');
    expect(tools.single.toolName, 'cua_run_code');
    expect(tools.single.ptcCount, 3);
  });

  test('② 旧 host durable 无 ptcCount + tool/ptc-dispatch-start×2 → ptcCount==2', () {
    work.sendSinkForTest = (_) {};
    work.subscribe('S');
    ingest(1, 'turn/start', {'turn': 1});
    ingest(2, 'tool/ptc-dispatch-start', {
      'rootCallId': 'call_R',
      'subCallId': 'call_R:ptc:1',
      'name': 'cua',
    });
    ingest(3, 'tool/ptc-dispatch-start', {
      'rootCallId': 'call_R',
      'subCallId': 'call_R:ptc:2',
      'name': 'cua',
    });
    ingest(4, 'tool/call', {
      'callId': 'call_R',
      'name': 'cua_run_code',
      'arguments': '{}',
    });
    ingest(5, 'tool/result', {
      'callId': 'call_R',
      'message': toolResultMessage('call_R'),
    });
    ingest(6, 'assistant/message', assistantEvent('最终答案'));
    ingest(7, 'turn/end', {
      'turn': 1,
      'reason': {'kind': 'completed'},
    });
    final tools = allToolRows();
    expect(tools, hasLength(1));
    expect(tools.single.toolName, 'cua_run_code');
    expect(tools.single.ptcCount, 2, reason: '旧 host 按 rootCallId 统计 dispatch-start');
  });

  test('③ 旧 host 子调用 echo 防御：`:ptc:` echo 跳过并剪枝，无 cua 工具行', () {
    work.sendSinkForTest = (_) {};
    work.subscribe('S');
    ingest(1, 'turn/start', {'turn': 1});
    ingest(2, 'tool/call', {
      'callId': 'call_R',
      'name': 'cua_run_code',
      'arguments': '{}',
    });
    ingest(3, 'tool/result', {
      'callId': 'call_R',
      'message': toolResultMessage('call_R'),
    });
    ingest(4, 'assistant/message', assistantEvent('最终答案'));
    ingest(5, 'turn/end', {
      'turn': 1,
      'reason': {'kind': 'completed'},
    });
    // 旧 host（≤1.2.5）把 PTC 子调用当独立 seq=-1 回声推送
    work.debugIngestEventForTest({
      'type': 'tool/call',
      'seq': -1,
      'time': 1700000000006,
      'data': {
        'callId': 'call_R:ptc:1',
        'name': 'cua',
        'arguments': '{"method":"activate"}',
      },
    });
    work.debugIngestEventForTest({
      'type': 'tool/result',
      'seq': -1,
      'time': 1700000000007,
      'data': {
        'callId': 'call_R:ptc:1',
        'message': toolResultMessage('call_R:ptc:1'),
      },
    });
    final tools = allToolRows();
    expect(tools.where((t) => t.toolName == 'cua'), isEmpty,
        reason: 'PTC 子调用不得落成工具行');
    expect(tools, hasLength(1), reason: '只有 root 那一条工具行');
    expect(tools.single.toolName, 'cua_run_code');
    expect(work.debugPendingEchoCountForTest(), 0, reason: '`:ptc:` 回声被剪枝');
  });

  test('④ live root result echo 带 ptcCount=5 → root 工具行回填 5', () {
    work.sendSinkForTest = (_) {};
    work.subscribe('S');
    ingest(1, 'turn/start', {'turn': 1});
    work.debugIngestEventForTest({
      'type': 'tool/call',
      'seq': -1,
      'time': 1700000000002,
      'data': {
        'callId': 'call_R',
        'name': 'cua_run_code',
        'arguments': '{}',
      },
    });
    work.debugIngestEventForTest({
      'type': 'tool/result',
      'seq': -1,
      'time': 1700000000003,
      'data': {
        'callId': 'call_R',
        'ptcCount': 5,
        'message': toolResultMessage('call_R'),
      },
    });
    final tools = allToolRows();
    expect(tools, hasLength(1));
    expect(tools.single.toolName, 'cua_run_code');
    expect(tools.single.ptcCount, 5, reason: 'live result echo 的 data.ptcCount 回填 root 行');
  });

  test('⑤ cua_run_code 参数剥掉 code（旧 host 兼容）：argsText 只留 description', () {
    work.sendSinkForTest = (_) {};
    work.subscribe('S');
    ingest(1, 'turn/start', {'turn': 1});
    ingest(2, 'tool/call', {
      'callId': 'call_R',
      'name': 'cua_run_code',
      'arguments':
          '{"code":"await cua.activate({title:\\"画图\\"})","description":"激活画图窗口"}',
    });
    ingest(3, 'tool/result', {
      'callId': 'call_R',
      'message': toolResultMessage('call_R'),
    });
    ingest(4, 'turn/end', {
      'turn': 1,
      'reason': {'kind': 'completed'},
    });
    final tools = allToolRows();
    expect(tools, hasLength(1));
    final args = tools.single.argsText ?? '';
    expect(args, contains('激活画图窗口'), reason: 'description 保留');
    expect(args, isNot(contains('cua.activate')), reason: 'PTC 程序正文不显示');
    expect(args, isNot(contains('"code"')), reason: 'code 字段被剥离');
  });
}
