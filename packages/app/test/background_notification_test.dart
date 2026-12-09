// A6 会话完成提醒（契约 #5）：
// - 前台抑制矩阵（含 homeTab/workTabIndex/subscribedId）；
// - 通知正文只含「工作区 · 会话」；
// - 后台事件 → showSessionDone（标题/正文/铃声参数）；
// - 通知点击 → 切工作页签并订阅会话；
// - NotificationBridge 的冷启动点击取走语义。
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

  Future<LensStore> makeStore({Map<String, Object> seed = const {}}) async {
    SharedPreferences.setMockInitialValues(Map<String, Object>.from(seed));
    return LensStore(await SharedPreferences.getInstance());
  }

  WorkSessionDoneEvent event({
    String sessionId = 's-1',
    String? sessionTitle = '修复登录',
    String workspaceTitle = '工作区A',
  }) =>
      WorkSessionDoneEvent(
        sessionId: sessionId,
        sessionTitle: sessionTitle,
        workspaceTitle: workspaceTitle,
        at: DateTime(2026, 12, 6),
      );

  group('shouldSuppressSessionDone', () {
    test('后台：默认也发（不受前台抑制影响）', () {
      expect(
        shouldSuppressSessionDone(
          foreground: false,
          notifySilentInForeground: true,
          homeTab: 0,
          workTab: 1,
          subscribedId: null,
          sessionId: 's-1',
        ),
        isFalse,
      );
    });

    test('前台 + 默认「前台时不提醒」→ 抑制', () {
      expect(
        shouldSuppressSessionDone(
          foreground: true,
          notifySilentInForeground: true,
          homeTab: 0,
          workTab: 1,
          subscribedId: null,
          sessionId: 's-1',
        ),
        isTrue,
      );
    });

    test('前台 + 关闭「前台时不提醒」+ 正停在该会话 → 抑制', () {
      expect(
        shouldSuppressSessionDone(
          foreground: true,
          notifySilentInForeground: false,
          homeTab: 1,
          workTab: 1,
          subscribedId: 's-1',
          sessionId: 's-1',
        ),
        isTrue,
      );
    });

    test('前台 + 关闭「前台时不提醒」+ 不在工作页签 → 发', () {
      expect(
        shouldSuppressSessionDone(
          foreground: true,
          notifySilentInForeground: false,
          homeTab: 0,
          workTab: 1,
          subscribedId: 's-1',
          sessionId: 's-1',
        ),
        isFalse,
      );
    });

    test('前台 + 关闭「前台时不提醒」+ 订阅的是别的会话 → 发', () {
      expect(
        shouldSuppressSessionDone(
          foreground: true,
          notifySilentInForeground: false,
          homeTab: 1,
          workTab: 1,
          subscribedId: 's-2',
          sessionId: 's-1',
        ),
        isFalse,
      );
    });

    test('工作页签不存在（workTab=-1）→ 永远不按"正在看"抑制', () {
      expect(
        shouldSuppressSessionDone(
          foreground: true,
          notifySilentInForeground: false,
          homeTab: -1,
          workTab: -1,
          subscribedId: 's-1',
          sessionId: 's-1',
        ),
        isFalse,
      );
    });
  });

  group('buildSessionDoneText', () {
    test('只拼「工作区 · 会话」', () {
      expect(
        WorkNotificationService.buildSessionDoneText(
          workspaceTitle: '工作区A',
          sessionTitle: '修复登录',
        ),
        '工作区A · 修复登录',
      );
    });

    test('工作区为空 → 未分组；会话为空 → 未命名会话', () {
      expect(
        WorkNotificationService.buildSessionDoneText(
          workspaceTitle: '  ',
          sessionTitle: '   ',
        ),
        '未分组 · 未命名会话',
      );
      expect(
        WorkNotificationService.buildSessionDoneText(
          workspaceTitle: '工作区A',
          sessionTitle: null,
        ),
        '工作区A · 未命名会话',
      );
    });
  });

  group('reminderSummary', () {
    test('默认：后台关 + 提醒需开启后台活动', () async {
      final store = await makeStore();
      expect(reminderSummary(store), '后台活动关闭 · 提醒需开启后台活动');
    });

    test('后台开 + 关闭「前台时不提醒」', () async {
      final store = await makeStore();
      await store.setBackgroundActivityEnabled(true);
      await store.setNotifySilentInForeground(false);
      expect(reminderSummary(store), '后台活动开启 · 会话完成前台+后台提醒');
    });

    test('后台开 + 默认仅后台提醒', () async {
      final store = await makeStore();
      await store.setBackgroundActivityEnabled(true);
      expect(reminderSummary(store), '后台活动开启 · 会话完成仅后台提醒');
    });

    test('消息提醒关闭优先展示', () async {
      final store = await makeStore();
      await store.setNotifySessionDone(false);
      expect(reminderSummary(store), '后台活动关闭 · 消息提醒关闭');
    });
  });

  group('NotificationBridge', () {
    late List<MethodCall> calls;

    setUp(() {
      calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(NotificationBridge.channel, (call) async {
        calls.add(call);
        switch (call.method) {
          case 'getInitialTap':
            return 's-cold';
          case 'pickRingtone':
            return <String, String>{'uri': '', 'title': '静音'};
          default:
            return null;
        }
      });
    });

    tearDown(() {
      NotificationBridge.instance.onSessionTap = null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(NotificationBridge.channel, null);
    });

    test('showSessionDone 参数透传（标题/正文/铃声）', () async {
      await NotificationBridge.instance.showSessionDone(
        sessionId: 's-1',
        title: '会话已完成',
        body: '工作区A · 修复登录',
        soundUri: '',
      );
      final call = calls.singleWhere((c) => c.method == 'showSessionDone');
      final args = call.arguments as Map;
      expect(args['sessionId'], 's-1');
      expect(args['title'], '会话已完成');
      expect(args['body'], '工作区A · 修复登录');
      expect(args['soundUri'], '');
    });

    test('pickRingtone 静音映射为 uri="" + title=静音', () async {
      final pick = await NotificationBridge.instance.pickRingtone(null);
      expect(pick, isNotNull);
      expect(pick!.uri, '');
      expect(pick.title, '静音');
    });

    test('consumeInitialTap 取走冷启动 sessionId 并回调', () async {
      String? tapped;
      NotificationBridge.instance.onSessionTap = (sid) => tapped = sid;
      await NotificationBridge.instance.consumeInitialTap();
      expect(tapped, 's-cold');
    });

    test('consumeInitialTap 并发调用合并成一次（冷启动首帧 + resumed 同到）',
        () async {
      final taps = <String>[];
      NotificationBridge.instance.onSessionTap = taps.add;
      // 两个调用同时发出：原生「取走即清空」只会给一次值，但 Dart 侧各自
      // await 后都会回调——不合并的话同会话会被跳两次。
      await Future.wait([
        NotificationBridge.instance.consumeInitialTap(),
        NotificationBridge.instance.consumeInitialTap(),
      ]);
      expect(taps, ['s-cold']);
    });

    test('fallbackRingtoneTitle：null=系统默认，空串=静音', () {
      expect(NotificationBridge.fallbackRingtoneTitle(null), '系统默认');
      expect(NotificationBridge.fallbackRingtoneTitle(''), '静音');
      expect(
        NotificationBridge.fallbackRingtoneTitle('content://ringtone/1'),
        'content://ringtone/1',
      );
    });
  });

  group('WorkNotificationService', () {
    late List<MethodCall> calls;
    late StreamController<WorkSessionDoneEvent> events;

    setUp(() {
      calls = <MethodCall>[];
      events = StreamController<WorkSessionDoneEvent>.broadcast();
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

    testWidgets('后台事件 → 发通知（正文只含工作区·会话，铃声透传）', (tester) async {
      final store = await makeStore();
      await store.setBackgroundActivityEnabled(true);
      await store.setNotifySoundUri('');
      final subscribed = ValueNotifier<String?>(null);
      WorkNotificationService.instance.init(
        store: store,
        events: events.stream,
        subscribedId: subscribed,
      );
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      events.add(event());
      await tester.pump();
      final shown = calls.where((c) => c.method == 'showSessionDone').toList();
      expect(shown, hasLength(1));
      final args = shown.single.arguments as Map;
      expect(args['title'], '会话已完成');
      expect(args['body'], '工作区A · 修复登录');
      expect(args['soundUri'], '');
      expect(args['sessionId'], 's-1');
      await events.close();
    });

    testWidgets('后台事件 + 后台活动关闭 → 不发（迟到帧不该在离开 App 后弹）',
        (tester) async {
      final store = await makeStore();
      final subscribed = ValueNotifier<String?>(null);
      WorkNotificationService.instance.init(
        store: store,
        events: events.stream,
        subscribedId: subscribed,
      );
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      events.add(event());
      await tester.pump();
      expect(calls.where((c) => c.method == 'showSessionDone'), isEmpty);
      await events.close();
    });

    testWidgets('同一会话 5 秒内的重复完成事件只发一次（host 重连重放）',
        (tester) async {
      final store = await makeStore();
      await store.setBackgroundActivityEnabled(true);
      final subscribed = ValueNotifier<String?>(null);
      WorkNotificationService.instance.init(
        store: store,
        events: events.stream,
        subscribedId: subscribed,
      );
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      events.add(event(sessionId: 's-1'));
      events.add(event(sessionId: 's-1'));
      events.add(event(sessionId: 's-2'));
      await tester.pump();
      final shown = calls.where((c) => c.method == 'showSessionDone').toList();
      expect(
        shown.map((c) => (c.arguments as Map)['sessionId']),
        ['s-1', 's-2'],
        reason: '同会话去重，别的会话不受影响',
      );
      await events.close();
    });

    testWidgets('前台默认「前台时不提醒」→ 不发', (tester) async {
      final store = await makeStore();
      final subscribed = ValueNotifier<String?>(null);
      WorkNotificationService.instance.init(
        store: store,
        events: events.stream,
        subscribedId: subscribed,
      );
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      events.add(event());
      await tester.pump();
      expect(calls.where((c) => c.method == 'showSessionDone'), isEmpty);
      await events.close();
    });

    testWidgets('关闭「前台时不提醒」+ 正停在该会话 → 抑制', (tester) async {
      final store = await makeStore();
      await store.setNotifySilentInForeground(false);
      final subscribed = ValueNotifier<String?>('s-1');
      WorkNotificationService.instance.init(
        store: store,
        events: events.stream,
        subscribedId: subscribed,
      );
      workTabIndex = 1;
      homeTab.value = 1;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      events.add(event(sessionId: 's-1'));
      await tester.pump();
      expect(calls.where((c) => c.method == 'showSessionDone'), isEmpty);
      await events.close();
    });

    testWidgets('关闭「前台时不提醒」+ 在别的页签 → 发（前台不受后台活动开关影响）',
        (tester) async {
      final store = await makeStore();
      await store.setNotifySilentInForeground(false);
      final subscribed = ValueNotifier<String?>('s-1');
      WorkNotificationService.instance.init(
        store: store,
        events: events.stream,
        subscribedId: subscribed,
      );
      workTabIndex = 1;
      homeTab.value = 0;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      events.add(event(sessionId: 's-1'));
      await tester.pump();
      expect(calls.where((c) => c.method == 'showSessionDone'), hasLength(1));
      await events.close();
    });

    testWidgets('消息提醒总开关关闭 → 不发', (tester) async {
      final store = await makeStore();
      await store.setNotifySessionDone(false);
      final subscribed = ValueNotifier<String?>(null);
      WorkNotificationService.instance.init(
        store: store,
        events: events.stream,
        subscribedId: subscribed,
      );
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      events.add(event());
      await tester.pump();
      expect(calls.where((c) => c.method == 'showSessionDone'), isEmpty);
      await events.close();
    });

    test('通知点击 → 切工作页签并订阅会话', () async {
      final store = await makeStore();
      final subscribed = ValueNotifier<String?>(null);
      WorkNotificationService.instance.init(
        store: store,
        events: const Stream<WorkSessionDoneEvent>.empty(),
        subscribedId: subscribed,
      );
      workTabIndex = 2;
      homeTab.value = 0;
      WorkNotificationService.instance.openSession('sess-1');
      expect(homeTab.value, 2);
      expect(WorkStore.instance.subscribedId.value, 'sess-1');
    });

    test('工作页签不存在时点击通知 → 忽略', () async {
      final store = await makeStore();
      final subscribed = ValueNotifier<String?>(null);
      WorkNotificationService.instance.init(
        store: store,
        events: const Stream<WorkSessionDoneEvent>.empty(),
        subscribedId: subscribed,
      );
      workTabIndex = -1;
      homeTab.value = 0;
      WorkNotificationService.instance.openSession('sess-1');
      expect(homeTab.value, 0);
      expect(WorkStore.instance.subscribedId.value, isNull);
    });
  });
}
