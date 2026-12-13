// A6 设置页：提醒与后台子页的通道调用、铃声副标题、提示文案；
// 以及 H2 版本显示归一化（v 前缀/构建号不重复、不误报不一致）。
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lens_mate/core/api.dart';
import 'package:lens_mate/core/background_service.dart';
import 'package:lens_mate/core/notification_service.dart';
import 'package:lens_mate/features/settings/settings_subpages.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('版本归一化（H2 本地实现）', () {
    test('去 v 前缀 / 构建号，补足三段', () {
      expect(normalizeVersionLabel('v1.2.3'), '1.2.3');
      expect(normalizeVersionLabel('V1.2.3'), '1.2.3');
      expect(normalizeVersionLabel('1.2.3+39'), '1.2.3');
      expect(normalizeVersionLabel('  v1.2  '), '1.2.0');
      expect(normalizeVersionLabel(''), '0.0.0');
      expect(normalizeVersionLabel('abc'), '0.0.0');
    });

    test('显示统一 v + 归一化版本；空值显示 —', () {
      expect(formatVersionLabel('v1.2.3+39'), 'v1.2.3');
      expect(formatVersionLabel('1.2.3'), 'v1.2.3');
      expect(formatVersionLabel(null), '—');
      expect(formatVersionLabel('  '), '—');
    });

    test('两端版本归一化后比较：v1.2.3 与 1.2.3+39 视为一致', () {
      expect(
        normalizeVersionLabel('v1.2.3') == normalizeVersionLabel('1.2.3+39'),
        isTrue,
      );
      expect(
        normalizeVersionLabel('v1.2.3') == normalizeVersionLabel('1.2.4'),
        isFalse,
      );
    });
  });

  group('ReminderBackgroundSettingsPage', () {
    late List<MethodCall> bgCalls;
    late List<MethodCall> notifCalls;

    setUp(() {
      bgCalls = <MethodCall>[];
      notifCalls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(BackgroundService.channel, (call) async {
        bgCalls.add(call);
        switch (call.method) {
          case 'isRunning':
            return false;
          case 'isIgnoringBatteryOptimizations':
            return false;
          case 'requestIgnoreBatteryOptimizations':
            return true;
          default:
            return null;
        }
      });
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(NotificationBridge.channel, (call) async {
        notifCalls.add(call);
        switch (call.method) {
          case 'areNotificationsEnabled':
            return true;
          case 'ringtoneTitle':
            return '系统默认';
          case 'requestNotificationPermission':
            return true;
          case 'pickRingtone':
            return <String, String>{
              'uri': 'content://media/internal/audio/media/7',
              'title': '清脆铃声',
            };
          default:
            return null;
        }
      });
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(BackgroundService.channel, null);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(NotificationBridge.channel, null);
    });

    Future<LensStore> makeStore() async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final store = LensStore(await SharedPreferences.getInstance());
      await store.addServer(PairedServer(
        id: 'id-1',
        name: '工作电脑',
        host: '127.0.0.1',
        port: 8791,
        deviceId: 'dev-1',
        deviceName: 'phone',
        deviceModel: 'test',
        token: 'tok',
      ));
      return store;
    }

    Future<void> pumpPage(WidgetTester tester, LensStore store, {VoidCallback? onChanged}) async {
      await tester.pumpWidget(MaterialApp(
        home: ReminderBackgroundSettingsPage(
          store: store,
          onChanged: onChanged ?? () {},
        ),
      ));
      await tester.pumpAndSettle();
    }

    testWidgets('默认状态：后台活动关 + 消息提醒开 + 后台提醒提示', (tester) async {
      final store = await makeStore();
      await pumpPage(tester, store);

      expect(find.text('提醒与后台'), findsOneWidget);
      expect(find.widgetWithText(SwitchListTile, '后台活动'), findsOneWidget);
      expect(find.text('电池优化'), findsOneWidget);
      expect(find.text('厂商自启动'), findsOneWidget);
      expect(find.text('通知权限'), findsOneWidget);
      expect(find.widgetWithText(SwitchListTile, '消息提醒'), findsOneWidget);
      expect(find.text('提醒铃声'), findsOneWidget);
      expect(find.text('系统默认'), findsOneWidget);
      expect(find.widgetWithText(SwitchListTile, '前台时不提醒'), findsOneWidget);
      expect(
        find.textContaining('后台提醒需开启后台活动'),
        findsOneWidget,
        reason: 'notifySessionDone 开 + backgroundActivity 关时必须提示',
      );
      // 页面比一屏长：滚到底再断言最后一条。
      await tester.scrollUntilVisible(find.text('发送测试提醒'), 200);
      // 玻璃卡分组后页面更高，ensureVisible 的跳转要再泵一帧才落到
      // RenderObject 上（否则随后的 tap 仍按旧坐标命中屏幕外）。
      await tester.pumpAndSettle();
      expect(find.text('发送测试提醒'), findsOneWidget);
      expect(store.backgroundActivityEnabled, isFalse);
      expect(store.notifySessionDone, isTrue);
      expect(
        store.notifySilentInForeground,
        isTrue,
        reason: '「前台时不提醒」默认打开',
      );
    });

    testWidgets('打开后台活动 → 落盘并启动前台服务', (tester) async {
      final store = await makeStore();
      var changed = 0;
      await pumpPage(tester, store, onChanged: () => changed++);

      await tester.tap(find.widgetWithText(SwitchListTile, '后台活动'));
      await tester.pumpAndSettle();

      expect(store.backgroundActivityEnabled, isTrue);
      expect(
        bgCalls.map((c) => c.method),
        contains('start'),
        reason: '开启后台活动且已配对时应拉起前台服务',
      );
      expect(changed, greaterThan(0));
      expect(find.textContaining('后台提醒需开启后台活动'), findsNothing);
    });

    testWidgets('拨开关不阻塞 UI：点击后第一帧开关即翻转（不等原生往返）',
        (tester) async {
      // 卡顿回归护栏：旧实现在回调里串行 await 写盘 + 权限 + sync + 三次
      // 原生查询才 setState，开关的视觉状态要等整串跑完才动。这里把原生
      // 通道的每个方法都挂上一个未完成的 Completer（模拟慢系统），只 pump
      // 一帧就断言开关已经翻转。
      final pending = <Completer<Object?>>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(BackgroundService.channel, (call) {
        final c = Completer<Object?>();
        pending.add(c);
        return c.future;
      });
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(NotificationBridge.channel, (call) {
        final c = Completer<Object?>();
        pending.add(c);
        return c.future;
      });
      final store = await makeStore();
      await tester.pumpWidget(MaterialApp(
        home: ReminderBackgroundSettingsPage(store: store, onChanged: () {}),
      ));
      await tester.pump();

      await tester.tap(find.widgetWithText(SwitchListTile, '后台活动'));
      await tester.pump(); // 仅一帧，原生调用全部悬而未决
      expect(
        tester
            .widget<SwitchListTile>(
              find.widgetWithText(SwitchListTile, '后台活动'),
            )
            .value,
        isTrue,
        reason: '开关必须在这一帧就翻转，不能等原生往返',
      );
      // 放行所有悬着的原生调用，页面应正常收尾。
      for (final c in pending) {
        if (!c.isCompleted) c.complete(null);
      }
      await tester.pumpAndSettle();
    });

    testWidgets('选择铃声 → 落盘 Uri 并更新副标题', (tester) async {
      final store = await makeStore();
      await pumpPage(tester, store);

      await tester.tap(find.text('提醒铃声'));
      await tester.pumpAndSettle();

      expect(store.notifySoundUri, 'content://media/internal/audio/media/7');
      expect(find.text('清脆铃声'), findsOneWidget);
      expect(
        notifCalls.map((c) => c.method),
        contains('pickRingtone'),
      );
    });

    testWidgets('试听铃声 → 调 previewRingtone', (tester) async {
      final store = await makeStore();
      await pumpPage(tester, store);

      await tester.tap(find.byTooltip('试听'));
      await tester.pumpAndSettle();

      final call = notifCalls.singleWhere((c) => c.method == 'previewRingtone');
      expect((call.arguments as Map)['uri'], isNull, reason: '默认铃声传 null');
    });

    testWidgets('关闭消息提醒 → 落盘，铃声与前台选项置灰', (tester) async {
      final store = await makeStore();
      await pumpPage(tester, store);

      await tester.tap(find.widgetWithText(SwitchListTile, '消息提醒'));
      await tester.pumpAndSettle();

      expect(store.notifySessionDone, isFalse);
      expect(
        tester.widget<ListTile>(find.widgetWithText(ListTile, '提醒铃声')).enabled,
        isFalse,
      );
      expect(
        tester
            .widget<SwitchListTile>(
              find.widgetWithText(SwitchListTile, '前台时不提醒'),
            )
            .onChanged,
        isNull,
      );
    });

    testWidgets('「前台时不提醒」开关方向正向：默认开，关掉后落盘 false',
        (tester) async {
      final store = await makeStore();
      await pumpPage(tester, store);

      final tile = find.widgetWithText(SwitchListTile, '前台时不提醒');
      // 页面比一屏长，这一项在首屏之外：先滚进来再点（直接 tap 会落在
      // 渲染树之外，点不中）。
      await tester.ensureVisible(tile);
      await tester.pumpAndSettle();
      expect(tester.widget<SwitchListTile>(tile).value, isTrue);

      await tester.tap(tile);
      await tester.pumpAndSettle();

      expect(store.notifySilentInForeground, isFalse);
      expect(tester.widget<SwitchListTile>(tile).value, isFalse);
    });

    testWidgets('发送测试提醒 → 调 showSessionDone', (tester) async {
      final store = await makeStore();
      await pumpPage(tester, store);

      await tester.scrollUntilVisible(find.text('发送测试提醒'), 200);
      await tester.pumpAndSettle();
      await tester.tap(find.text('发送测试提醒'));
      await tester.pumpAndSettle();

      final call = notifCalls.singleWhere((c) => c.method == 'showSessionDone');
      expect((call.arguments as Map)['title'], '会话已完成');
    });
  });
}
