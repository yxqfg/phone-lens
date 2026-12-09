// 问题 9 回归：工作页会话页按系统返回键，应该退回「工作」tab 的会话列表，
// 而不是把整个 App 挪到后台（用户原话："怎么回到主页闪一下直接退出APP了"）。
//
// 根因：会话切换不是路由（WorkScreen.build 按 subscribedId 在 _SessionList /
// _ChatView 之间换 widget，全程无 Navigator.push，路由栈只有 HomeScreen 一个
// 路由），而 SDK 的 ModalRoute.onPopInvokedWithResult 会**遍历调用 _popEntries
// 里每一个 entry 的回调**、不区分是谁否决了 pop。于是按一次返回键，内外两层
// PopScope 同时触发：内层 _leaveSession() 退回列表（"闪一下"），外层
// moveTaskToBack() 把 App 挪到后台（"直接退出"）。
//
// 外层的让位依赖 `_popEntries` 的遍历顺序 = 注册顺序（Set<PopEntry> 为
// LinkedHashSet，外层在 widget 树更浅处 → didChangeDependencies 先跑 → 先注册
// → 回调先执行 → 此刻内层还没清 subscribedId）。这是**隐式依赖**，本文件用
// 两组用例把它钉死：
//   · A 组：最小复现，直接记录两个回调的执行顺序，并给出反例（顺序反转就会
//     误退后台）——顺序一旦不是「外层先」，B 组的断言立刻会红。
//   · B 组：真实 HomeScreen 树上的行为回归（会话页 / 会话列表 / 其它 tab ×
//     后台活动开 / 关，以及顶部返回箭头、错误态「返回列表」按钮）。
//
// 注意两个 finder 陷阱（踩过）：
//   · find.byType(PopScope) 匹配的是 PopScope<dynamic>，而树上是
//     PopScope<Object>（_wrapPopScope 没写类型实参，按 child 推断）——精确
//     runtimeType 比对不相等，必须用 `w is PopScope` 谓词。
//   · IndexedStack 的非选中 tab 是 **offstage**，默认 skipOffstage 的 finder
//     找不到它（find.byType(WorkScreen) 返回 0）。用例里先把 homeTab 切到
//     工作 tab，模拟"用户正停在会话页"的真实场景。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lens_mate/core/api.dart';
import 'package:lens_mate/core/background_service.dart';
import 'package:lens_mate/core/global_link.dart';
import 'package:lens_mate/features/work/work_screen.dart';
import 'package:lens_mate/features/work/work_store.dart';
import 'package:lens_mate/main.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // find.byType(PopScope) 因泛型实参不相等而失效，统一用谓词。
  Finder popScopes() => find.byWidgetPredicate((w) => w is PopScope);

  // ── A 组：SDK 契约——_popEntries 按注册顺序遍历，外层先注册先回调 ──────────
  group('A 组 PopScope 注册/回调顺序（让位成立的前提）', () {
    testWidgets('外层 PopScope（祖先）先注册 → 回调先执行，读到内层尚未清掉的会话 id',
        (tester) async {
      final order = <String>[];
      String? sid = 'S'; // 模拟 WorkStore.subscribedId

      await tester.pumpWidget(MaterialApp(
        home: PopScope(
          canPop: false,
          onPopInvokedWithResult: (didPop, _) {
            // 与 main.dart 的让位逻辑同构
            order.add('outer:read sid=$sid');
            if (sid != null) return; // 会话页开着 → 让位
            order.add('outer:moveTaskToBack');
          },
          child: Builder(
            builder: (context) => PopScope(
              canPop: false,
              onPopInvokedWithResult: (didPop, _) {
                order.add('inner:leaveSession');
                sid = null;
              },
              child: const SizedBox.shrink(),
            ),
          ),
        ),
      ));
      await tester.pump();

      await WidgetsBinding.instance.handlePopRoute();
      await tester.pump();

      // 关键：外层先跑，且此刻 sid 还是 'S' —— 让位因此成立。
      expect(order, <String>['outer:read sid=S', 'inner:leaveSession']);
      expect(order, isNot(contains('outer:moveTaskToBack')));
      expect(sid, isNull, reason: '内层仍必须把会话退掉');
    });

    testWidgets('反例（顺序反转）：若内层先跑，外层读到 null 就会误退后台', (tester) async {
      final order = <String>[];
      String? sid = 'S';

      // 把「内层」摆到祖先位置：注册顺序反转，模拟让位前提被破坏的情形。
      await tester.pumpWidget(MaterialApp(
        home: PopScope(
          canPop: false,
          onPopInvokedWithResult: (didPop, _) {
            order.add('inner:leaveSession');
            sid = null;
          },
          child: Builder(
            builder: (context) => PopScope(
              canPop: false,
              onPopInvokedWithResult: (didPop, _) {
                order.add('outer:read sid=$sid');
                if (sid != null) return;
                order.add('outer:moveTaskToBack');
              },
              child: const SizedBox.shrink(),
            ),
          ),
        ),
      ));
      await tester.pump();

      await WidgetsBinding.instance.handlePopRoute();
      await tester.pump();

      // 证明「顺序」确实是隐式依赖：顺序一反转，同样的让位代码就会退后台。
      expect(order, <String>[
        'inner:leaveSession',
        'outer:read sid=null',
        'outer:moveTaskToBack',
      ]);
    });

    testWidgets('同一次返回键会让两层回调都触发（双触发根因本身）', (tester) async {
      final order = <String>[];
      await tester.pumpWidget(MaterialApp(
        home: PopScope(
          canPop: false,
          onPopInvokedWithResult: (didPop, _) => order.add('outer'),
          child: Builder(
            builder: (context) => PopScope(
              canPop: false,
              onPopInvokedWithResult: (didPop, _) => order.add('inner'),
              child: const SizedBox.shrink(),
            ),
          ),
        ),
      ));
      await tester.pump();

      await WidgetsBinding.instance.handlePopRoute();
      await tester.pump();

      // ModalRoute.onPopInvokedWithResult 遍历所有 entry，不区分谁否决了 pop。
      expect(order, <String>['outer', 'inner']);
    });
  });

  // ── B 组：真实 HomeScreen 树上的行为回归 ────────────────────────────────
  group('B 组 HomeScreen 返回键语义（问题 9）', () {
    late List<String> bgCalls;

    /// 装一个记录 BackgroundService 原生调用的 handler（只关心 moveTaskToBack）。
    void mockBackgroundChannel() {
      bgCalls = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(BackgroundService.channel, (call) async {
        bgCalls.add(call.method);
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

    int moveTaskToBackCount() =>
        bgCalls.where((m) => m == 'moveTaskToBack').length;

    Future<LensStore> makeStore({required bool background}) async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'lens.backgroundActivity': background,
        'lens.workBeta': true,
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

    /// 泵真实的 HomeScreen。WorkStore 是单例：sendSinkForTest 拦住所有发帧，
    /// 不让它朝 127.0.0.1 真连。
    Future<LensStore> pumpHome(
      WidgetTester tester, {
      required bool background,
    }) async {
      mockBackgroundChannel();
      final store = await makeStore(background: background);
      WorkStore.instance.sendSinkForTest = (_) {};
      await tester.pumpWidget(MaterialApp(home: HomeScreen(store: store)));
      await tester.pump();
      return store;
    }

    /// 收尾：卸载整棵树 + detach 单例，再把取景页/工作 socket 遗留的
    /// FakeTimer 放干净（否则 testWidgets 的 !timersPending 不变量会炸）。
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

    /// 切到「工作」tab 并进入会话页（内层 PopScope 由此挂上路由）。
    /// 必须先切 tab：IndexedStack 的隐藏子节点是 offstage，默认 finder 找不到。
    Future<void> enterSession(WidgetTester tester, {String sid = 'S'}) async {
      homeTab.value = workTabIndex; // main.dart 在 build 里赋好的真实槽位
      await tester.pump();
      WorkStore.instance.subscribedId.value = sid;
      await tester.pump();
    }

    setUp(() {
      WorkStore.instance.detach();
      homeTab.value = 0;
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(BackgroundService.channel, null);
    });

    // ── 场景 1：会话页按系统返回 ───────────────────────────────────────────
    testWidgets('会话页 + 后台活动开：按返回 → 退回会话列表，不 moveTaskToBack', (tester) async {
      await pumpHome(tester, background: true);
      await enterSession(tester);

      expect(WorkStore.instance.subscribedId.value, 'S');

      await WidgetsBinding.instance.handlePopRoute();
      await tester.pump();

      expect(WorkStore.instance.subscribedId.value, isNull,
          reason: '内层 PopScope 必须把会话退掉，回到会话列表');
      expect(moveTaskToBackCount(), 0,
          reason: '会话页按返回不得把 App 挪到后台（问题 9 的"直接退出 App"）');

      await teardownTree(tester);
    });

    // ── 场景 2：会话列表按系统返回（现有语义，不得改） ─────────────────────
    testWidgets('会话列表 + 后台活动开：按返回 → moveTaskToBack（保持原样）', (tester) async {
      await pumpHome(tester, background: true);
      homeTab.value = workTabIndex;
      await tester.pump();
      expect(WorkStore.instance.subscribedId.value, isNull);

      await WidgetsBinding.instance.handlePopRoute();
      await tester.pump();

      expect(moveTaskToBackCount(), 1, reason: '会话列表按返回仍应退后台（现有语义）');

      await teardownTree(tester);
    });

    // ── 场景 3：其它 tab 按系统返回（现有语义，不得改） ────────────────────
    testWidgets('其它 tab（历史）+ 后台活动开：按返回 → moveTaskToBack（保持原样）', (tester) async {
      await pumpHome(tester, background: true);
      homeTab.value = workTabIndex + 1; // 工作 beta 开启时：0 取景 / 1 工作 / 2 历史
      await tester.pump();

      await WidgetsBinding.instance.handlePopRoute();
      await tester.pump();

      expect(moveTaskToBackCount(), 1, reason: '其它 tab 按返回仍应退后台（现有语义）');

      await teardownTree(tester);
    });

    // ── 场景 4：后台活动关闭时的同一根因（顺带修掉） ───────────────────────
    testWidgets('会话页 + 后台活动关：按返回 → 退回列表，不 moveTaskToBack', (tester) async {
      await pumpHome(tester, background: false);
      await enterSession(tester);

      await WidgetsBinding.instance.handlePopRoute();
      await tester.pump();

      expect(WorkStore.instance.subscribedId.value, isNull);
      expect(moveTaskToBackCount(), 0,
          reason: '外层回调里的 moveTaskToBack 不受 canPop 门控——'
              '后台活动关闭时同一个双触发同样会把 App 挪到后台');

      await teardownTree(tester);
    });

    // ── 场景 5：从标签页主页再按返回键（保持原样） ─────────────────────────
    testWidgets('会话列表 + 后台活动关：外层 canPop=true → 系统默认 pop，不 moveTaskToBack',
        (tester) async {
      await pumpHome(tester, background: false);
      expect(WorkStore.instance.subscribedId.value, isNull);

      await WidgetsBinding.instance.handlePopRoute();
      await tester.pump();

      // canPop=true 且没有内层否决 → 路由真的被 pop 掉（系统默认退出语义）。
      expect(moveTaskToBackCount(), 0,
          reason: '后台活动关闭时返回键保持系统默认退出，不走 moveTaskToBack');

      await teardownTree(tester);
    });

    // ── 场景 6：会话页点顶部返回箭头（与系统返回键一致） ───────────────────
    testWidgets('会话页点顶部返回箭头 → 退回列表，不 moveTaskToBack', (tester) async {
      await pumpHome(tester, background: true);
      await enterSession(tester);

      final backArrow = find.byIcon(Icons.arrow_back);
      expect(backArrow, findsOneWidget, reason: '会话页 AppBar 的返回箭头');
      await tester.tap(backArrow);
      await tester.pump();

      expect(WorkStore.instance.subscribedId.value, isNull);
      expect(moveTaskToBackCount(), 0, reason: '顶部箭头与系统返回键语义必须一致');

      await teardownTree(tester);
    });

    // ── 场景 7：会话页错误态「返回列表」按钮（与系统返回键一致） ───────────
    testWidgets('会话页错误态「返回列表」→ 退回列表，不 moveTaskToBack', (tester) async {
      await pumpHome(tester, background: true);
      await enterSession(tester);

      // 驱动 _ChatView 的错误分支：items 空 + loading 关 + snapshotError 非空
      final work = WorkStore.instance;
      work.items.value = [];
      work.loadingSnapshot.value = false;
      work.snapshotPhase.value = WorkSnapshotPhase.idle;
      work.snapshotError.value = '加载会话超时，请检查电脑端连接';
      await tester.pump();

      final backToList = find.text('返回列表');
      expect(backToList, findsOneWidget, reason: '错误态必须渲染「返回列表」按钮');
      await tester.tap(backToList);
      await tester.pump();

      expect(work.subscribedId.value, isNull);
      expect(moveTaskToBackCount(), 0);

      await teardownTree(tester);
    });

    // ── 场景 8：结构前提——外层 PopScope 是内层的祖先 ───────────────────────
    testWidgets('会话页开着时恰好两层 PopScope，且外层是内层的祖先（注册顺序前提）',
        (tester) async {
      await pumpHome(tester, background: true);
      await enterSession(tester);

      final all = popScopes();
      expect(all, findsNWidgets(2), reason: '外层（main.dart）+ 内层（work_screen.dart）');

      final inner = find.descendant(of: find.byType(WorkScreen), matching: popScopes());
      expect(inner, findsOneWidget, reason: '内层 PopScope 属于会话页');

      // 外层是内层的祖先 → didChangeDependencies 先跑 → 先注册 → 回调先执行。
      final ancestors = find.ancestor(of: inner, matching: popScopes());
      expect(ancestors, findsOneWidget, reason: '外层 PopScope 必须是内层的祖先');

      await teardownTree(tester);
    });

    // ── 场景 9：已知副作用——会话开着但用户切到别的 tab ─────────────────────
    // 让位只读 subscribedId、不看当前 tab：会话页在隐藏的 IndexedStack 子树里
    // 仍然挂在内层 PopScope 上，按返回键时内层照样消费成「退回列表」。因此
    // 「会话开着 + 停在其它 tab」时外层同样让位、不退后台——与改动前
    // （内层退列表 + 外层退后台同时发生）相比，只少了「退后台」这一半。
    // 这里如实钉住该行为，供后续决定是否按 tab 收紧让位条件。
    testWidgets('会话开着但停在其它 tab：按返回 → 内层仍退列表，外层让位（不 moveTaskToBack）',
        (tester) async {
      await pumpHome(tester, background: true);
      await enterSession(tester);
      homeTab.value = 0; // 切回取景，会话页留在隐藏子树里
      await tester.pump();
      expect(WorkStore.instance.subscribedId.value, 'S');

      await WidgetsBinding.instance.handlePopRoute();
      await tester.pump();

      expect(WorkStore.instance.subscribedId.value, isNull,
          reason: '隐藏 tab 的内层 PopScope 依然注册在路由上，照常消费返回键');
      expect(moveTaskToBackCount(), 0,
          reason: '外层让位只读 subscribedId，不看当前 tab');

      await teardownTree(tester);
    });
  });
}
