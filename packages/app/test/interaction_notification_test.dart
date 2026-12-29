// 1.3.8：审批/提问系统提醒（独立渠道 showInteraction / cancelInteraction）
//
// - NotificationBridge 参数透传（sessionId/cardId/title/body/soundUri）；
// - 后台 + 提问/审批卡事件 → showInteraction，正文只含「工作区 · 会话」；
// - 同一 cardId 重放只响一次（重连/订阅重放去重），不同 cardId 各自响；
// - settled 事件 → cancelInteraction(cardId)；
// - 前台默认「前台时不提醒」/ 消息提醒总开关关闭 → 不响（与会话完成一致）。
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lens_mate/core/api.dart';
import 'package:lens_mate/core/global_link.dart';
import 'package:lens_mate/core/notification_service.dart';
import 'package:lens_mate/features/work/work_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<LensStore> makeStore() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    return LensStore(await SharedPreferences.getInstance());
  }

  WorkInteractionAlertEvent alert({
    String cardId = 'wi-1',
    String kind = 'question',
    String sessionId = 's-1',
  }) => WorkInteractionAlertEvent(
    sessionId: sessionId,
    cardId: cardId,
    kind: kind,
    toolName: 'ask_user_question',
    questionCount: 1,
    sessionTitle: '修复登录',
    workspaceTitle: '工作区A',
    at: DateTime(2026, 12, 29),
  );

  group('NotificationBridge', () {
    late List<MethodCall> calls;

    setUp(() {
      calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(NotificationBridge.channel, (call) async {
            calls.add(call);
            return null;
          });
    });

    tearDown(() {
      NotificationBridge.instance.onSessionTap = null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(NotificationBridge.channel, null);
    });

    test('showInteraction 参数透传（sessionId/cardId/title/body/soundUri）', () async {
      await NotificationBridge.instance.showInteraction(
        sessionId: 's-1',
        cardId: 'wi-1',
        title: '模型向你提问',
        body: '工作区A · 修复登录',
        soundUri: '',
      );
      final call = calls.singleWhere((c) => c.method == 'showInteraction');
      final args = call.arguments as Map;
      expect(args['sessionId'], 's-1');
      expect(args['cardId'], 'wi-1');
      expect(args['title'], '模型向你提问');
      expect(args['body'], '工作区A · 修复登录');
      expect(args['soundUri'], '');
    });

    test('cancelInteraction 参数透传（cardId）', () async {
      await NotificationBridge.instance.cancelInteraction('wi-1');
      final call = calls.singleWhere((c) => c.method == 'cancelInteraction');
      expect((call.arguments as Map)['cardId'], 'wi-1');
    });
  });

  group('WorkNotificationService 提问/审批提醒', () {
    late List<MethodCall> calls;
    late StreamController<WorkInteractionAlertEvent> alerts;
    late StreamController<String> settled;

    setUp(() {
      calls = <MethodCall>[];
      alerts = StreamController<WorkInteractionAlertEvent>.broadcast();
      settled = StreamController<String>.broadcast();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(NotificationBridge.channel, (call) async {
            calls.add(call);
            return null;
          });
    });

    tearDown(() {
      WorkNotificationService.instance.dispose();
      homeTab.value = 0;
      workTabIndex = -1;
      WorkStore.instance.detach();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(NotificationBridge.channel, null);
    });

    void initService(
      LensStore store, {
      ValueNotifier<String?>? subscribed,
    }) {
      WorkNotificationService.instance.init(
        store: store,
        events: const Stream<WorkSessionDoneEvent>.empty(),
        subscribedId: subscribed ?? ValueNotifier<String?>(null),
        interactionEvents: alerts.stream,
        interactionSettledEvents: settled.stream,
      );
    }

    testWidgets('后台 + 提问卡事件 → showInteraction（标题/正文/cardId/铃声）', (tester) async {
      final store = await makeStore();
      await store.setBackgroundActivityEnabled(true);
      await store.setNotifySoundUri('');
      initService(store);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      alerts.add(alert(kind: 'question', cardId: 'wi-1'));
      await tester.pump();
      final shown = calls.where((c) => c.method == 'showInteraction').toList();
      expect(shown, hasLength(1));
      final args = shown.single.arguments as Map;
      expect(args['title'], '模型向你提问');
      expect(args['body'], '工作区A · 修复登录');
      expect(args['cardId'], 'wi-1');
      expect(args['sessionId'], 's-1');
      expect(args['soundUri'], '');
      await alerts.close();
      await settled.close();
    });

    testWidgets('同一 cardId 重放只响一次；不同 cardId 各自响', (tester) async {
      final store = await makeStore();
      await store.setBackgroundActivityEnabled(true);
      initService(store);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      alerts.add(alert(cardId: 'wi-1'));
      alerts.add(alert(cardId: 'wi-1'));
      alerts.add(alert(cardId: 'wi-2', kind: 'approval'));
      await tester.pump();
      final shown = calls.where((c) => c.method == 'showInteraction').toList();
      expect(
        shown.map((c) => (c.arguments as Map)['cardId']),
        ['wi-1', 'wi-2'],
      );
      expect((shown.last.arguments as Map)['title'], '等待你的审批');
      await alerts.close();
      await settled.close();
    });

    testWidgets('settled 事件 → cancelInteraction(cardId)', (tester) async {
      final store = await makeStore();
      await store.setBackgroundActivityEnabled(true);
      initService(store);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      alerts.add(alert(cardId: 'wi-1'));
      settled.add('wi-1');
      await tester.pump();
      final cancelled = calls.where((c) => c.method == 'cancelInteraction').toList();
      expect(cancelled, hasLength(1));
      expect((cancelled.single.arguments as Map)['cardId'], 'wi-1');
      await alerts.close();
      await settled.close();
    });

    testWidgets('前台默认「前台时不提醒」→ 不响（与正常设置一致）', (tester) async {
      final store = await makeStore();
      initService(store);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      alerts.add(alert());
      await tester.pump();
      expect(calls.where((c) => c.method == 'showInteraction'), isEmpty);
      await alerts.close();
      await settled.close();
    });

    testWidgets('消息提醒总开关关闭 → 不响', (tester) async {
      final store = await makeStore();
      await store.setNotifySessionDone(false);
      await store.setBackgroundActivityEnabled(true);
      initService(store);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      alerts.add(alert());
      await tester.pump();
      expect(calls.where((c) => c.method == 'showInteraction'), isEmpty);
      await alerts.close();
      await settled.close();
    });
  });
}
