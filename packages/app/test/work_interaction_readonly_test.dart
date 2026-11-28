// 需求4 回归：审批待办的只读镜像（手机腿 answerable:false / 无真 payload 条目）
//
// - informationalPending 是 approvals × pendingRequests 的派生（work_store
//   _rederiveInformational）：只读镜像绝不进 pendingRequests —— 那张表会被
//   _hasPendingQuestion 当真提问消费、会被 approval_state 的 interactionIds
//   对账当作已 settle 删掉。
// - 用例①：订阅后 host subscribe-replay 的 approval_request 进 pendingRequests
//   且渲染可操作卡（拒绝 / 允许一次）。
// - 用例②：answerable:false 的 approval_state 渲染只读镜像卡且无操作按钮。
// - 用例③：gone 语义 —— host 回「该请求已结束（可能在电脑端已处理）」→ 卡
//   移除 + snackbar「该请求已在电脑端处理完成」；「已超时关闭」→ 卡转
//   answerable=false 只读态保留（本机不可代答）。
// - 用例④：旧 host（无 answerable 字段）→「正在同步待办详情…」+ 刷新按钮，
//   pending_interactions_req 12 秒无 ack →「插件可能版本过旧」文案。
//
// harness 仿 work_interaction_test（pumpApp）+ work_multi_device_test
// （feedFrameForTest 直接分发）。sink 对 pending_interactions_req /
// approval_answer 同步回 ack，避免 12 秒 Future.timeout timer 泄漏进 widget
// 测试的 pending-timer 检查（work_command_bubble_test 同款坑）；需要真超时
// 路径的用例④用 pump(13s) 推进 FakeAsync 时钟让 timer 自然触发，同时把
// subscribe 的 12s snapshot timer 一并消化。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lens_mate/core/api.dart' show LensStore;
import 'package:lens_mate/features/work/work_screen.dart';
import 'package:lens_mate/features/work/work_store.dart';

void main() {
  final work = WorkStore.instance;

  tearDown(() {
    work.sendSinkForTest = null;
    work.detach(); // cancel snapshot/ping timers + 清全部 in-memory 状态
  });

  /// pending_interactions_req 的自动 ack 响应器：subscribe()/kick() 的
  /// unawaited 补发若无人应答会挂 12 秒 Future.timeout timer，泄漏进
  /// widget 测试结束时的 pending-timer 检查 —— 这里同步回 ok，future
  /// 立即完成、timeout timer 同轮取消。
  void autoAckPendingReq(Map<String, dynamic> frame) {
    if (frame['type'] == 'pending_interactions_req') {
      work.feedFrameForTest({'type': 'work_ack', 'reqId': frame['reqId'], 'ok': true, 'data': <String, dynamic>{}});
    }
  }

  /// 与 work_interaction_test 同款壳：MediaQuery(disableAnimations) 压掉
  /// _Cursor 的无限闪烁动画（pumpAndSettle/pump 定时推进才可能收敛）。
  /// beta 开关默认关 → WorkScreen.initState 的 attach 走 detach 快路径，
  /// 不建 socket；会话进入由测试手动 work.subscribe(...) 驱动。
  Future<void> pumpApp(WidgetTester tester, void Function(Map<String, dynamic>) sink) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final store = LensStore(await SharedPreferences.getInstance());
    work.sendSinkForTest = sink;
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (c) => MediaQuery(
          data: MediaQuery.of(c).copyWith(disableAnimations: true),
          child: WorkScreen(store: store),
        ),
      ),
    ));
  }

  /// 让测试结束时不再有任何 pending timer：snapshot 超时(12s)、请求超时
  /// (12s)、snackbar 自动消失(4s)全部随虚拟时钟触发消化。
  Future<void> drainTimers(WidgetTester tester) => tester.pump(const Duration(seconds: 13));

  testWidgets('① 订阅后收到重放 approval_request → 进 pendingRequests 且渲染可操作卡', (tester) async {
    await pumpApp(tester, autoAckPendingReq);
    work.subscribe('S1');
    await tester.pump(); // subscribedId → _ChatView
    // host subscribe-replay：真 payload 卡（id 幂等，重放不产生双卡）
    work.feedFrameForTest({
      'type': 'approval_request',
      'sessionId': 'S1',
      'id': 'i1',
      'kind': 'approval',
      'toolName': 'bash',
      'reason': '需要批准执行部署脚本',
    });
    work.feedFrameForTest({
      'type': 'approval_request',
      'sessionId': 'S1',
      'id': 'i1',
      'kind': 'approval',
      'toolName': 'bash',
      'reason': '需要批准执行部署脚本',
    });
    await tester.pump();

    expect(work.pendingRequests.value.map((c) => c.id), ['i1'], reason: '重放真卡进 pendingRequests（id 幂等）');
    expect(work.informationalPending.value, isEmpty, reason: '有真卡片的条目不得再出只读镜像');
    expect(find.text('拒绝'), findsOneWidget);
    expect(find.text('允许一次'), findsOneWidget, reason: '渲染可操作卡：审批按钮可见');
    await drainTimers(tester);
  });

  testWidgets('② answerable:false 的 approval_state → 只读镜像卡，无任何操作按钮', (tester) async {
    await pumpApp(tester, autoAckPendingReq);
    work.subscribe('S1');
    await tester.pump();
    // 富化 approval_state：手机腿已超时（answerable:false），无 approval_request
    work.feedFrameForTest({
      'type': 'approval_state',
      'sessionId': 'S1',
      'pending': [
        {'id': 'i2', 'kind': 'approval', 'toolName': 'bash', 'displayReason': '部署脚本待确认', 'answerable': false},
      ],
    });
    await tester.pump();

    expect(work.pendingRequests.value, isEmpty, reason: '只读镜像绝不进 pendingRequests');
    expect(work.informationalPending.value.map((a) => a.id), ['i2']);
    expect(find.textContaining('手机端已超过可接管时限'), findsOneWidget, reason: 'answerable:false = 终态文案');
    expect(find.textContaining('部署脚本待确认'), findsOneWidget, reason: 'displayReason 上卡');
    expect(find.text('bash'), findsOneWidget, reason: 'toolName chip 上卡');
    expect(find.text('拒绝'), findsNothing);
    expect(find.text('允许一次'), findsNothing);
    expect(find.text('提交回答'), findsNothing, reason: '只读卡无任何操作按钮');
    await drainTimers(tester);
  });

  testWidgets('③ gone 语义：host 回「该请求已结束」→ 卡移除 + snackbar 提示', (tester) async {
    await pumpApp(tester, (frame) {
      if (frame['type'] == 'approval_answer') {
        work.feedFrameForTest({
          'type': 'work_ack',
          'reqId': frame['reqId'],
          'ok': false,
          'reason': '该请求已结束（可能在电脑端已处理）',
        });
      } else {
        autoAckPendingReq(frame);
      }
    });
    work.subscribe('S1');
    await tester.pump();
    work.feedFrameForTest({'type': 'approval_request', 'sessionId': 'S1', 'id': 'i3', 'kind': 'approval', 'toolName': 'bash'});
    await tester.pump();
    expect(find.text('允许一次'), findsOneWidget);

    await tester.tap(find.text('允许一次'));
    await tester.pump(); // microtask：ack ok:false + reason → gone → 移卡
    await tester.pump(); // snackbar 动画帧

    expect(work.pendingRequests.value.map((c) => c.id), isEmpty, reason: 'gone = 卡已移除（resolved 广播丢失的本端兜底）');
    expect(find.text('该请求已在电脑端处理完成'), findsOneWidget, reason: 'gone 时 snackbar 提示');
    expect(find.text('允许一次'), findsNothing);
    await drainTimers(tester);
  });

  testWidgets('④ 旧 host 无 answerable →「正在同步待办详情…」，刷新 12 秒无 ack →「版本过旧」文案', (tester) async {
    await pumpApp(tester, (_) {}); // 不回任何 ack = 模拟旧 host
    work.subscribe('S1');
    await tester.pump();
    // 旧 host：pending[] 只有 id/toolName/reason，answerable 缺省 → null
    work.feedFrameForTest({
      'type': 'approval_state',
      'sessionId': 'S1',
      'pending': [
        {'id': 'i4', 'toolName': 'bash', 'reason': '旧 host 条目'},
      ],
    });
    await tester.pump();

    expect(work.informationalPending.value.map((a) => a.id), ['i4'], reason: '没有真卡片的条目进只读镜像');
    expect(work.pendingRequests.value, isEmpty);
    expect(find.text('正在同步待办详情…'), findsOneWidget, reason: 'answerable 未知 = 同步中文案');
    expect(find.text('bash'), findsOneWidget);

    await tester.tap(find.byTooltip('刷新待办'), warnIfMissed: false); // 只读镜像卡上的刷新按钮（tooltip 定位，避开页面其他 refresh 图标）
    await tester.pump();
    // 12 秒真实超时：旧 host 不回 ack → requestPendingInteractions 返回 false
    await tester.pump(const Duration(seconds: 13));
    expect(find.textContaining('未能获取待办内容'), findsOneWidget);
    expect(find.textContaining('版本过旧'), findsOneWidget, reason: '拉取超时后切「插件可能版本过旧」终态文案');
    await drainTimers(tester);
  });

  test('⑤ store 级：answer 回「已超时关闭」→ 卡转 answerable=false 只读态保留，不报 gone', () async {
    work.sendSinkForTest = (frame) {
      if (frame['type'] == 'question_answer') {
        work.feedFrameForTest({'type': 'work_ack', 'reqId': frame['reqId'], 'ok': false, 'reason': '该请求已超时关闭'});
      } else {
        autoAckPendingReq(frame);
      }
    };
    work.subscribe('S1');
    work.feedFrameForTest({
      'type': 'approval_request',
      'sessionId': 'S1',
      'id': 'i5',
      'kind': 'question',
      'questions': [
        {'id': 'q1', 'question': '继续吗?', 'options': [{'label': '继续'}, {'label': '停止'}]},
      ],
    });
    final card = work.pendingRequests.value.single;
    final outcome = await work.answerQuestion(card, [
      {'id': 'q1', 'selected': ['继续']},
    ]);
    expect(outcome.gone, isFalse, reason: '超时关闭 ≠ 已处理,卡不消失');
    expect(outcome.error, contains('已超时关闭'));
    expect(card.answerable, false, reason: '手机腿过期 → 真卡就地转只读');
    expect(work.pendingRequests.value.map((c) => c.id), ['i5'], reason: '只读态保留（状态条改「本机不可代答」）');
  });
}
