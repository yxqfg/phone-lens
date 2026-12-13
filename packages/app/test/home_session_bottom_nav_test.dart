// 工作页进入会话时隐藏窄屏底部 NavigationBar（把 60dp 还给会话视口/输入区），
// 退出会话回到会话列表时恢复；宽屏 NavigationRail 不受影响。
//
// 泵 HomeScreen 的成本评估（结论：可行，沿用 work_back_key_test.dart 的泵法）：
//   · HomeScreen 需要配对的 LensStore.server → mock prefs + addServer 即可；
//   · WorkStore 是单例且会话内会真连 socket → sendSinkForTest 拦住所有发帧；
//   · 相机/原生通道在 widget 测试里不会真正初始化（取景页只挂在 IndexedStack
//     的 offstage 子树里），无需额外 mock；后台服务通道只需回 isRunning=false。
//   · 默认测试表面 800x600 是「宽 > 高」→ isWideLayout=true 会走 NavigationRail，
//     所以窄屏用例必须显式把 view 设成 400x900（dpr=1）。
//
// 用例分两层：shouldHideHomeNav 纯函数（条件真值表）+ 真实 HomeScreen 树上
// 的底栏显隐回归（进入/退出会话、切 tab、宽屏、Beta 关闭）。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lens_mate/core/api.dart';
import 'package:lens_mate/core/background_service.dart';
import 'package:lens_mate/core/global_link.dart';
import 'package:lens_mate/features/work/work_store.dart';
import 'package:lens_mate/main.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // ── 纯函数：隐藏条件真值表 ─────────────────────────────────────────────
  group('shouldHideHomeNav', () {
    test('工作 tab + 会话内 → true', () {
      expect(shouldHideHomeNav(tab: 1, workTab: 1, subscribedId: 'S'), isTrue);
    });

    test('工作 tab + 会话列表（无会话）→ false', () {
      expect(shouldHideHomeNav(tab: 1, workTab: 1, subscribedId: null), isFalse);
    });

    test('非工作 tab 即使会话还开着（隐藏子树里）→ false', () {
      expect(shouldHideHomeNav(tab: 0, workTab: 1, subscribedId: 'S'), isFalse);
      expect(shouldHideHomeNav(tab: 2, workTab: 1, subscribedId: 'S'), isFalse);
    });

    test('workTab=-1（工作 Beta 关闭）→ false', () {
      expect(shouldHideHomeNav(tab: -1, workTab: -1, subscribedId: 'S'), isFalse);
      expect(shouldHideHomeNav(tab: 0, workTab: -1, subscribedId: 'S'), isFalse);
      expect(shouldHideHomeNav(tab: 1, workTab: -1, subscribedId: 'S'), isFalse);
    });
  });

  // ── 真实 HomeScreen 树上的回归 ────────────────────────────────────────
  group('HomeScreen 窄屏底栏随会话显隐', () {
    void mockBackgroundChannel() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(BackgroundService.channel, (call) async {
        switch (call.method) {
          case 'isRunning':
            return false;
          case 'isIgnoringBatteryOptimizations':
            return false;
          default:
            return null;
        }
      });
    }

    Future<LensStore> makeStore({bool workBeta = true}) async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'lens.backgroundActivity': false,
        'lens.workBeta': workBeta,
      });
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

    /// 泵真实的 HomeScreen。size 决定窄/宽布局：400x900 → 窄屏（NavigationBar），
    /// 900x500 → 宽屏（NavigationRail）。WorkStore 是单例：sendSinkForTest
    /// 拦住所有发帧，不让它朝 127.0.0.1 真连。
    Future<LensStore> pumpHome(
      WidgetTester tester, {
      bool workBeta = true,
      required Size size,
    }) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      mockBackgroundChannel();
      final store = await makeStore(workBeta: workBeta);
      WorkStore.instance.sendSinkForTest = (_) {};
      await tester.pumpWidget(MaterialApp(home: HomeScreen(store: store)));
      await tester.pump();
      return store;
    }

    /// 切到「工作」tab（必须先切：IndexedStack 的隐藏子节点是 offstage，且
    /// 底栏显隐条件本身就要求当前停在 workTab）。
    Future<void> goWorkTab(WidgetTester tester) async {
      homeTab.value = workTabIndex;
      await tester.pump();
    }

    Future<void> enterSession(WidgetTester tester, {String sid = 'S'}) async {
      WorkStore.instance.subscribedId.value = sid;
      await tester.pump();
    }

    /// 收尾：卸载整棵树 + detach 单例，再把取景页/工作 socket 遗留的 FakeTimer
    /// 放干净（否则 testWidgets 的 !timersPending 不变量会炸）。
    Future<void> teardownTree(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox.shrink());
      WorkStore.instance.sendSinkForTest = null;
      WorkStore.instance.detach();
      BackgroundService.resetForTest();
      homeTab.value = 0;
      await tester.pump(const Duration(seconds: 30));
      await tester.pump(const Duration(seconds: 30));
      await tester.pump();
    }

    setUp(() {
      WorkStore.instance.detach();
      homeTab.value = 0;
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(BackgroundService.channel, null);
      // 单例防泄漏：即使某个用例中途失败，也不把非空会话 id 带进别的测试。
      if (WorkStore.instance.subscribedId.value != null) {
        WorkStore.instance.subscribedId.value = null;
      }
    });

    testWidgets('进入会话 → NavigationBar 消失；退出会话 → 恢复', (tester) async {
      await pumpHome(tester, size: const Size(400, 900));
      expect(find.byType(NavigationRail), findsNothing, reason: '窄屏走底栏');
      expect(find.byType(NavigationBar), findsOneWidget,
          reason: '会话列表仍显示底栏');

      await goWorkTab(tester);
      expect(find.byType(NavigationBar), findsOneWidget,
          reason: '工作 tab 的会话列表不隐藏底栏');

      await enterSession(tester);
      expect(find.byType(NavigationBar), findsNothing,
          reason: '会话内让出 60dp 给视口/输入区');
      expect(WorkStore.instance.subscribedId.value, 'S');

      WorkStore.instance.subscribedId.value = null;
      await tester.pump();
      expect(find.byType(NavigationBar), findsOneWidget,
          reason: '退出会话回到列表必须恢复原布局');

      await teardownTree(tester);
    });

    testWidgets('会话开着但切到其它 tab → 底栏回来；切回工作 tab → 再次隐藏',
        (tester) async {
      await pumpHome(tester, size: const Size(400, 900));
      await goWorkTab(tester);
      await enterSession(tester);
      expect(find.byType(NavigationBar), findsNothing);

      homeTab.value = 0; // 会话页留在隐藏的 IndexedStack 子树里
      await tester.pump();
      expect(find.byType(NavigationBar), findsOneWidget,
          reason: '其它 tab 需要底栏，哪怕会话 id 还挂着');

      await goWorkTab(tester);
      expect(find.byType(NavigationBar), findsNothing,
          reason: '切回仍在会话中的工作 tab，底栏继续隐藏');

      await teardownTree(tester);
    });

    testWidgets('宽屏（NavigationRail）不受影响：会话内轨道常驻', (tester) async {
      await pumpHome(tester, size: const Size(900, 500)); // 宽 > 高 → 宽屏
      expect(find.byType(NavigationRail), findsOneWidget);
      expect(find.byType(NavigationBar), findsNothing);

      await goWorkTab(tester);
      await enterSession(tester);

      expect(find.byType(NavigationRail), findsOneWidget,
          reason: '宽屏保持侧边轨道（本需求不动宽屏）');
      expect(find.byType(NavigationBar), findsNothing);

      await teardownTree(tester);
    });

    testWidgets('工作 Beta 关闭（workTabIndex=-1）→ 底栏常驻', (tester) async {
      await pumpHome(tester, size: const Size(400, 900), workBeta: false);
      expect(workTabIndex, -1);
      expect(find.byType(NavigationBar), findsOneWidget);

      // 极端情况：Beta 关掉时仍残留会话 id（会话子树已卸载）——不得隐藏底栏。
      await enterSession(tester);
      expect(find.byType(NavigationBar), findsOneWidget,
          reason: '工作 tab 不存在时隐藏条件必须为假');

      await teardownTree(tester);
    });
  });
}
