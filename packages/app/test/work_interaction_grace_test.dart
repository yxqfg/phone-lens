// 1.3.8 回归：审批/提问卡的超时宽限期（5 分钟后仍可答）与全局提醒事件流
//
// - ① 活卡到达 → interactionAlertEvents 发出（身份+摘要，不含正文）
// - ② answerable:false 的重放卡 → 不进 pendingRequests、不发提醒、发 settled
// - ③ timedOut:true 的活卡（宽限期）→ 可答卡带 timedOut；approval_state 同步
// - ④ 全局 interaction_alert（未订阅会话）→ 发提醒；alert_resolved → settled
// - ⑤ approval_state 对账移除 / approval_resolved / 作答成功 → settled
// - ⑥ 超时宽限期提问卡：提示文案 + 二次确认 + 「跳过提问」入口
// - ⑦ 未超时的普通提问卡：无提示、无跳过入口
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
    work.detach();
  });

  void autoAckPendingReq(Map<String, dynamic> frame) {
    if (frame['type'] == 'pending_interactions_req') {
      work.feedFrameForTest({
        'type': 'work_ack',
        'reqId': frame['reqId'],
        'ok': true,
        'data': <String, dynamic>{},
      });
    }
  }

  Future<void> pumpApp(
    WidgetTester tester,
    void Function(Map<String, dynamic>) sink,
  ) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final store = LensStore(await SharedPreferences.getInstance());
    work.sendSinkForTest = sink;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (c) => MediaQuery(
            data: MediaQuery.of(c).copyWith(disableAnimations: true),
            child: WorkScreen(store: store),
          ),
        ),
      ),
    );
  }

  Future<void> drainTimers(WidgetTester tester) =>
      tester.pump(const Duration(seconds: 13));

  Map<String, dynamic> questionFrame({
    String id = 'i1',
    bool timedOut = false,
    bool answerable = true,
  }) => {
    'type': 'approval_request',
    'sessionId': 'S1',
    'id': id,
    'kind': 'question',
    'toolName': 'ask_user_question',
    'timedOut': timedOut,
    'answerable': answerable,
    'questions': [
      {
        'id': 'q1',
        'question': '继续吗?',
        'options': [
          {'label': '继续'},
          {'label': '停止'},
        ],
      },
    ],
  };

  test('① 活卡到达 → interactionAlertEvents 发出（身份+摘要）；重放同 id 仍原样发出（去重在通知层）', () async {
    work.sendSinkForTest = (_) {};
    work.subscribe('S1');
    final alerts = <WorkInteractionAlertEvent>[];
    final sub = work.interactionAlertEvents.listen(alerts.add);
    work.feedFrameForTest({
      'type': 'approval_request',
      'sessionId': 'S1',
      'id': 'i1',
      'kind': 'approval',
      'toolName': 'bash',
      'reason': 'x',
    });
    work.feedFrameForTest({
      'type': 'approval_request',
      'sessionId': 'S1',
      'id': 'i1',
      'kind': 'approval',
      'toolName': 'bash',
      'reason': 'x',
    });
    await Future<void>.delayed(Duration.zero);
    expect(alerts, hasLength(2));
    expect(alerts.first.cardId, 'i1');
    expect(alerts.first.kind, 'approval');
    expect(alerts.first.toolName, 'bash');
    expect(work.pendingRequests.value.single.timedOut, isFalse);
    await sub.cancel();
  });

  test('② answerable:false 的重放卡 → 不进 pendingRequests、不发提醒、发 settled', () async {
    work.sendSinkForTest = (_) {};
    work.subscribe('S1');
    final alerts = <WorkInteractionAlertEvent>[];
    final settled = <String>[];
    final s1 = work.interactionAlertEvents.listen(alerts.add);
    final s2 = work.interactionSettledEvents.listen(settled.add);
    work.feedFrameForTest({
      'type': 'approval_request',
      'sessionId': 'S1',
      'id': 'i2',
      'kind': 'question',
      'answerable': false,
      'questions': [
        {'id': 'q1', 'question': '?'},
      ],
    });
    await Future<void>.delayed(Duration.zero);
    expect(work.pendingRequests.value, isEmpty);
    expect(alerts, isEmpty);
    expect(settled, ['i2']);
    await s1.cancel();
    await s2.cancel();
  });

  test('③ timedOut:true 的活卡（宽限期）→ 可答卡带 timedOut；approval_state 同步', () async {
    work.sendSinkForTest = (_) {};
    work.subscribe('S1');
    work.feedFrameForTest({
      'type': 'approval_request',
      'sessionId': 'S1',
      'id': 'i3',
      'kind': 'approval',
      'toolName': 'bash',
    });
    expect(work.pendingRequests.value.single.timedOut, isFalse);
    work.feedFrameForTest({
      'type': 'approval_state',
      'sessionId': 'S1',
      'pending': [
        {
          'id': 'i3',
          'kind': 'approval',
          'toolName': 'bash',
          'answerable': true,
          'timedOut': true,
        },
      ],
      'interactionIds': ['i3'],
    });
    expect(work.pendingRequests.value.single.timedOut, isTrue);
    expect(work.pendingRequests.value.single.answerable, isNot(false));
    expect(work.informationalPending.value, isEmpty);
  });

  test('④ 全局 interaction_alert（未订阅会话）→ 发提醒；alert_resolved → settled', () async {
    work.sendSinkForTest = (_) {};
    final alerts = <WorkInteractionAlertEvent>[];
    final settled = <String>[];
    final s1 = work.interactionAlertEvents.listen(alerts.add);
    final s2 = work.interactionSettledEvents.listen(settled.add);
    work.feedFrameForTest({
      'type': 'interaction_alert',
      'sessionId': 'S-other',
      'id': 'i4',
      'kind': 'question',
      'toolName': 'ask_user_question',
      'questionCount': 2,
      'createdAt': 1,
      'expiresAt': 2,
    });
    await Future<void>.delayed(Duration.zero);
    expect(alerts, hasLength(1));
    expect(alerts.single.sessionId, 'S-other');
    expect(alerts.single.cardId, 'i4');
    expect(alerts.single.questionCount, 2);
    expect(work.pendingRequests.value, isEmpty, reason: '全局提醒不建卡');
    work.feedFrameForTest({
      'type': 'interaction_alert_resolved',
      'sessionId': 'S-other',
      'id': 'i4',
    });
    await Future<void>.delayed(Duration.zero);
    expect(settled, ['i4']);
    await s1.cancel();
    await s2.cancel();
  });

  test('⑤ approval_state 对账移除 / approval_resolved / 作答成功 → settled', () async {
    work.sendSinkForTest = (frame) {
      if (frame['type'] == 'question_answer') {
        work.feedFrameForTest({
          'type': 'work_ack',
          'reqId': frame['reqId'],
          'ok': true,
        });
      } else {
        autoAckPendingReq(frame);
      }
    };
    work.subscribe('S1');
    final settled = <String>[];
    final sub = work.interactionSettledEvents.listen(settled.add);
    work.feedFrameForTest({
      'type': 'approval_request',
      'sessionId': 'S1',
      'id': 'a1',
      'kind': 'approval',
      'toolName': 'bash',
    });
    work.feedFrameForTest({
      'type': 'approval_request',
      'sessionId': 'S1',
      'id': 'a2',
      'kind': 'approval',
      'toolName': 'bash',
    });
    work.feedFrameForTest({
      'type': 'approval_state',
      'sessionId': 'S1',
      'pending': [
        {'id': 'a2', 'kind': 'approval', 'answerable': true},
      ],
      'interactionIds': ['a2'],
    });
    await Future<void>.delayed(Duration.zero);
    expect(settled, contains('a1'));
    work.feedFrameForTest({
      'type': 'approval_resolved',
      'sessionId': 'S1',
      'id': 'a2',
    });
    await Future<void>.delayed(Duration.zero);
    expect(settled, contains('a2'));

    work.feedFrameForTest(questionFrame(id: 'q3'));
    final card = work.pendingRequests.value.single;
    await work.answerQuestion(card, [
      {
        'id': 'q1',
        'selected': ['继续'],
      },
    ]);
    await Future<void>.delayed(Duration.zero);
    expect(settled.where((x) => x == 'q3'), isNotEmpty);
    await sub.cancel();
  });

  testWidgets('⑥ 超时宽限期的审批卡：提示文案 + 提交前二次确认（取消不发 / 仍要提交才发）', (tester) async {
    final sent = <Map<String, dynamic>>[];
    await pumpApp(tester, (frame) {
      sent.add(frame);
      if (frame['type'] == 'approval_answer') {
        work.feedFrameForTest({
          'type': 'work_ack',
          'reqId': frame['reqId'],
          'ok': true,
        });
      } else {
        autoAckPendingReq(frame);
      }
    });
    work.subscribe('S1');
    await tester.pump();
    work.feedFrameForTest({
      'type': 'approval_request',
      'sessionId': 'S1',
      'id': 'i6',
      'kind': 'approval',
      'toolName': 'bash',
      'timedOut': true,
    });
    await tester.pump();
    expect(find.textContaining('已超过 5 分钟，仍可在手机上处理'), findsOneWidget);

    await tester.tap(find.text('允许一次'));
    await tester.pumpAndSettle();
    expect(find.text('已超过 5 分钟'), findsOneWidget);
    expect(
      sent.where((f) => f['type'] == 'approval_answer'),
      isEmpty,
      reason: '确认弹窗未确认前不得发送',
    );
    await tester.tap(find.widgetWithText(TextButton, '取消'));
    await tester.pumpAndSettle();
    expect(sent.where((f) => f['type'] == 'approval_answer'), isEmpty);

    await tester.tap(find.text('允许一次'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '仍然提交'));
    await tester.pump();
    await tester.pump();
    final sentAnswers = sent.where((f) => f['type'] == 'approval_answer').toList();
    expect(sentAnswers, hasLength(1));
    expect(sentAnswers.single['outcome'], 'allowed-once');
    await drainTimers(tester);
  });

  testWidgets('⑦ 超时宽限期的提问卡：提示文案 + 「跳过提问，让模型继续」发空 selected', (tester) async {
    final sent = <Map<String, dynamic>>[];
    await pumpApp(tester, (frame) {
      sent.add(frame);
      if (frame['type'] == 'question_answer') {
        work.feedFrameForTest({
          'type': 'work_ack',
          'reqId': frame['reqId'],
          'ok': true,
        });
      } else {
        autoAckPendingReq(frame);
      }
    });
    work.subscribe('S1');
    await tester.pump();
    work.feedFrameForTest(questionFrame(id: 'i7', timedOut: true));
    await tester.pump();
    expect(find.textContaining('已超过 5 分钟，仍可在手机上处理'), findsOneWidget);
    expect(find.text('跳过提问，让模型继续'), findsOneWidget);

    final skipBtn = find.text('跳过提问，让模型继续');
    await tester.ensureVisible(skipBtn);
    await tester.pump();
    await tester.tap(skipBtn);
    await tester.pump();
    await tester.pump();
    final qa = sent.where((f) => f['type'] == 'question_answer').toList();
    expect(qa, hasLength(1));
    expect(qa.single['answers'], [
      {'id': 'q1', 'selected': <String>[]},
    ]);
    await drainTimers(tester);
  });

  testWidgets('⑧ 未超时的普通提问卡：无提示、无跳过入口', (tester) async {
    await pumpApp(tester, autoAckPendingReq);
    work.subscribe('S1');
    await tester.pump();
    work.feedFrameForTest(questionFrame(id: 'i8', timedOut: false));
    await tester.pump();
    expect(find.textContaining('已超过 5 分钟'), findsNothing);
    expect(find.text('跳过提问，让模型继续'), findsNothing);
    await drainTimers(tester);
  });
}
