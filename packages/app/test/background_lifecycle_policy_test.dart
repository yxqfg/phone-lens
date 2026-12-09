// A6 生命周期策略（契约 #4）：
// - shouldDropLinksOnPause：只有「paused + 后台活动关闭」才断连；
// - BackgroundService.sync：按偏好 + 是否已配对把前台服务同步到期望状态；
// - 原生通道缺失/拒绝时全部降级，不抛异常。
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lens_mate/core/api.dart';
import 'package:lens_mate/core/background_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('lensmate/background');

  Future<LensStore> makeStore({bool paired = false}) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final store = LensStore(await SharedPreferences.getInstance());
    if (paired) {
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
    }
    return store;
  }

  group('shouldDropLinksOnPause', () {
    test('paused + 后台活动关闭 → true（ui 断工作连接、取景关 socket）', () {
      expect(
        shouldDropLinksOnPause(
          AppLifecycleState.paused,
          backgroundEnabled: false,
        ),
        isTrue,
      );
    });

    test('paused + 后台活动开启 → false（后台维持连接）', () {
      expect(
        shouldDropLinksOnPause(
          AppLifecycleState.paused,
          backgroundEnabled: true,
        ),
        isFalse,
      );
    });

    test('其余生命周期状态一律 false（inactive 只释放相机，不断连接）', () {
      for (final state in [
        AppLifecycleState.resumed,
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.detached,
      ]) {
        expect(
          shouldDropLinksOnPause(state, backgroundEnabled: false),
          isFalse,
          reason: '$state 不应触发断连',
        );
        expect(
          shouldDropLinksOnPause(state, backgroundEnabled: true),
          isFalse,
          reason: '$state 不应触发断连',
        );
      }
    });
  });

  group('BackgroundService.sync', () {
    late List<MethodCall> calls;
    late bool running;

    setUp(() {
      calls = <MethodCall>[];
      running = false;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        switch (call.method) {
          case 'isRunning':
            return running;
          case 'isIgnoringBatteryOptimizations':
            return false;
          case 'requestIgnoreBatteryOptimizations':
            return true;
          case 'start':
            // 原生 startForegroundService 是异步的：返回时服务还没 onCreate，
            // isRunning 仍是 false（模拟真实竞态窗口）。
            return null;
          default:
            return null;
        }
      });
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
      // 单例状态跨用例复用：清掉上次同步留下的期望值。
      BackgroundService.resetForTest();
    });

    test('开启且已配对 → 服务未跑时 start', () async {
      final store = await makeStore(paired: true);
      await store.setBackgroundActivityEnabled(true);
      await BackgroundService.instance.sync(store);
      expect(calls.map((c) => c.method), contains('start'));
    });

    test('关闭 → 服务在跑时 stop', () async {
      final store = await makeStore(paired: true);
      await store.setBackgroundActivityEnabled(false);
      running = true;
      await BackgroundService.instance.sync(store);
      expect(calls.map((c) => c.method), contains('stop'));
    });

    test('开启但未配对 → 不启动服务', () async {
      final store = await makeStore();
      await store.setBackgroundActivityEnabled(true);
      await BackgroundService.instance.sync(store);
      expect(calls.map((c) => c.method), isNot(contains('start')));
    });

    test('已在运行且仍需要 → 不重复 start（幂等）', () async {
      final store = await makeStore(paired: true);
      await store.setBackgroundActivityEnabled(true);
      running = true;
      await BackgroundService.instance.sync(store);
      expect(calls.map((c) => c.method), isNot(contains('start')));
      expect(calls.map((c) => c.method), isNot(contains('stop')));
    });

    test('服务还没起来就被关掉 → 仍然发 stop（否则前台服务永远挂着）', () async {
      final store = await makeStore(paired: true);
      await store.setBackgroundActivityEnabled(true);
      await BackgroundService.instance.sync(store);
      expect(calls.map((c) => c.method), contains('start'));

      // 立刻关掉：原生服务还没 onCreate，isRunning 仍是 false。
      await store.setBackgroundActivityEnabled(false);
      running = false;
      calls.clear();
      await BackgroundService.instance.sync(store);
      expect(
        calls.map((c) => c.method),
        contains('stop'),
        reason: '只靠 isRunning 会漏发 stop，常驻通知停不掉',
      );
    });

    test('开启期间重复 sync 不叠加 start', () async {
      final store = await makeStore(paired: true);
      await store.setBackgroundActivityEnabled(true);
      await BackgroundService.instance.sync(store);
      calls.clear();
      await BackgroundService.instance.sync(store);
      await BackgroundService.instance.sync(store);
      expect(
        calls.where((c) => c.method == 'start'),
        isEmpty,
        reason: '已请求启动且服务尚未起来时不再重复 startService',
      );
    });

    test('并发 sync 合并成一次（设置子页 + main._refresh 同帧到达）', () async {
      final store = await makeStore(paired: true);
      await store.setBackgroundActivityEnabled(true);
      await Future.wait([
        BackgroundService.instance.sync(store),
        BackgroundService.instance.sync(store),
      ]);
      expect(
        calls.where((c) => c.method == 'isRunning'),
        hasLength(1),
        reason: '单飞：两次调用只付一次原生往返',
      );
    });

    test('moveTaskToBack 走原生通道', () async {
      await BackgroundService.instance.moveTaskToBack();
      expect(calls.map((c) => c.method), contains('moveTaskToBack'));
    });
  });
}
