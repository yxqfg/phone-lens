import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'core/api.dart';
import 'core/background_service.dart';
import 'core/cache_gc.dart';
import 'core/global_link.dart';
import 'core/notification_service.dart';
import 'core/perf_log.dart';
import 'core/routes.dart';
import 'core/update_check.dart';
import 'core/upload_queue.dart';
import 'features/camera/viewfinder_screen.dart';
import 'features/history/history_screen.dart';
import 'features/pair/pair_screen.dart';
import 'features/settings/settings_screen.dart';
import 'features/work/work_screen.dart';
import 'features/work/work_store.dart';
import 'ui/breakpoints.dart';
import 'ui/focus.dart';
import 'ui/theme_tokens.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // 仅 `--dart-define=PERF_LOG=true` 的实测包生效;正式包里是空操作。
  PerfLog.install();
  // keep the app UI always portrait (it doesn't follow the system auto-rotate);
  // the PC orientation is driven by the phone's SENSOR, not this lock.
  await SystemChrome.setPreferredOrientations([
    DeviceOrientation.portraitUp,
    DeviceOrientation.portraitDown,
  ]);
  final prefs = await SharedPreferences.getInstance();
  final store = LensStore(prefs);
  // 「仅 P2P 直连」默认开启：在建立任何连接之前把持久化值镜到全局
  globalP2pOnly = store.p2pOnly;
  // restore the on-disk upload queue and resume any shots a previous session
  // left behind — before the first frame, so the badge is correct immediately
  await UploadQueue.instance.init(store);
  // 通知桥先就绪：冷启动点击通知的 sessionId 要在首帧后立刻能取走；
  // 会话完成提醒服务同时订阅 WorkStore 的完成事件（A6）。
  await NotificationBridge.instance.init();
  WorkNotificationService.instance.init(
    store: store,
    events: WorkStore.instance.sessionDoneEvents,
    subscribedId: WorkStore.instance.subscribedId,
    interactionEvents: WorkStore.instance.interactionAlertEvents,
    interactionSettledEvents: WorkStore.instance.interactionSettledEvents,
  );
  // periodic send-history wipe selected by the user (startup / daily / …)
  await store.maybeAutoCleanHistory();
  // 启动清扫:image_picker 的选图副本(<cache>/<uuid>/)与 camera 的中断残留
  // 只涨不落(旧版本从不删,系统设置「缓存」因此堆到几十 MB)。只删这两类
  // 插件产物,不碰引擎缓存;不阻塞首帧。
  unawaited(sweepTransientCache());
  // Seed the theme-mode notifier from prefs BEFORE the first frame, so the
  // MaterialApp the user sees on launch already matches the stored choice
  // (the top-level notifier can't read the store by itself — see its doc).
  globalThemeMode.value = store.themeMode;
  // Seed the wallpaper notifiers before the first frame: the work session
  // view paints the stored image from frame one (壁纸只在会话页生效). A path
  // whose file vanished (app data cleared by some cleaner, manual delete)
  // degrades to "no wallpaper" instead of painting a broken image.
  final storedWallpaper = store.wallpaperPath;
  globalWallpaperPath.value = (storedWallpaper != null &&
          File(storedWallpaper).existsSync())
      ? storedWallpaper
      : null;
  globalWallpaperDim.value = store.wallpaperDim;
  runApp(LensApp(store: store));
  // 首帧后再碰原生后台服务：此时 FlutterEngine 已可处理 MethodChannel，
  // 也避免启动关键路径被系统弹窗/服务启动拖慢。
  WidgetsBinding.instance.addPostFrameCallback((_) {
    BackgroundService.instance.init(store);
    NotificationBridge.instance.consumeInitialTap();
  });
}

/// R6 theme mapping: persisted string ('system'/'light'/'dark') → ThemeMode.
/// Unknown values can't reach here (LensStore.themeMode degrades to system),
/// but the default arm keeps it safe anyway.
ThemeMode _resolveThemeMode(String v) => switch (v) {
      LensStore.themeLight => ThemeMode.light,
      LensStore.themeDark => ThemeMode.dark,
      _ => ThemeMode.system,
    };

/// Light theme (R6): same brand seed as dark; the key ColorScheme slots are
/// pinned explicitly to the PLColors light tokens so Material defaults (bars,
/// sheets, chips) stay coherent with the bubble/card palette instead of
/// drifting with fromSeed's generated shades.
final ThemeData _lightTheme = ThemeData(
  brightness: Brightness.light,
  useMaterial3: true,
  colorScheme: ColorScheme.fromSeed(
    seedColor: const Color(0xFF3B7CB5),
    brightness: Brightness.light,
  ).copyWith(
    primary: PLColors.light().accent,
    surface: PLColors.light().containerBg,
    onSurface: PLColors.light().textPrimary,
    onSurfaceVariant: PLColors.light().textSecondary,
    outline: PLColors.light().divider,
    outlineVariant: PLColors.light().divider,
    error: PLColors.light().danger,
  ),
  // 壁纸（B 批）不再全局铺底：Theme 保持原样，壁纸只在工作会话流内绘制。
  scaffoldBackgroundColor: PLColors.light().scaffoldBg,
);

/// Dark theme: the previous single `theme:` config moved in verbatim — dark
/// look-and-feel stays exactly as shipped (甲组契约 C10: 深色档观感不变).
final ThemeData _darkTheme = ThemeData(
  brightness: Brightness.dark,
  colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF3B7CB5), brightness: Brightness.dark),
  useMaterial3: true,
);

class LensApp extends StatelessWidget {
  final LensStore store;
  const LensApp({super.key, required this.store});

  @override
  Widget build(BuildContext context) {
    // LensApp is a StatelessWidget and HomeScreen._refresh can't reach above
    // it, so the only way a settings change re-themes the app live is this
    // top-level notifier subscription (R6 机制骨架, verdict-5 方案 A).
    return ValueListenableBuilder<String>(
      valueListenable: globalThemeMode,
      builder: (context, mode, _) => MaterialApp(
        title: 'PhoneLens',
        debugShowCheckedModeBanner: false,
        theme: _lightTheme,
        darkTheme: _darkTheme,
        themeMode: _resolveThemeMode(mode),
        home: HomeScreen(store: store),
        navigatorObservers: [routeObserver],
      ),
    );
  }
}

/// Whether the narrow-layout bottom NavigationBar must step aside: on the work
/// tab, a conversation is open, and the work tab actually exists (Beta on).
/// Hiding it hands the 60dp back to the conversation viewport / composer.
///
/// Only the narrow Scaffold consults this — wide layouts use a NavigationRail
/// and keep it regardless. `workTab` is -1 when the work tab isn't mounted, so
/// every `tab == workTab` comparison fails then; the explicit check just makes
/// that contract readable (and testable).
bool shouldHideHomeNav({
  required int tab,
  required int workTab,
  required String? subscribedId,
}) =>
    workTab >= 0 && tab == workTab && subscribedId != null;

class HomeScreen extends StatefulWidget {
  final LensStore store;
  const HomeScreen({super.key, required this.store});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with WidgetsBindingObserver {
  int _tab = 0;
  bool _updateDialogShown = false;

  /// Last verdict of [shouldHideHomeNav] rendered by [build]. The
  /// `subscribedId` listener compares against it so entering/leaving a
  /// conversation costs exactly one rebuild (the flip), not one per value
  /// change. Tab changes already rebuild through `_onHomeTab`, so build keeps
  /// this mirror in sync for both layouts.
  bool _hideBottomNav = false;

  bool get _shouldHideBottomNav => shouldHideHomeNav(
        tab: _tab,
        workTab: workTabIndex,
        subscribedId: WorkStore.instance.subscribedId.value,
      );

  void _onSubscribedIdChanged() {
    if (!mounted) return;
    // Only a flip matters: a rebuild while the verdict is already correct
    // would be wasted work (and WorkScreen rebuilds itself off the same
    // notifier anyway).
    if (_shouldHideBottomNav == _hideBottomNav) return;
    setState(() {});
  }

  /// Startup update check: EVERY launch (user request — no daily throttle).
  /// Silent on failure; a newer release pops the dialog AND lights the amber
  /// "有更新!" badge next to Settings → 检查更新 — unless the user tapped
  /// 今日忽略 earlier TODAY (the badge still lights; only the dialog stays
  /// quiet until tomorrow).
  Future<void> _maybeAutoCheckUpdate() async {
    final info = await checkForUpdate();
    if (!mounted) return;
    if (info == null) {
      // Check FAILED (host unreachable / network error): leave the badge
      // untouched — clearing it here would wrongly un-flag a newer release
      // the user could still install. Only a successful check that reports
      // no newer release clears the badge (below).
      return;
    }
    final newer = info.isNewer;
    await widget.store.setUpdateAvailable(newer);
    globalUpdateAvailable.value = newer;
    if (!info.isNewer || !mounted || _updateDialogShown) return;
    if (widget.store.updateSnoozedToday) return; // 今日忽略 in effect
    _updateDialogShown = true;
    await showUpdateDialog(context, info, onSnoozeToday: widget.store.snoozeUpdateForToday);
    _updateDialogShown = false;
  }

  void _refresh() {
    // 设置页改了「后台活动」：把前台服务同步到新状态（启动/停止）。
    // 走 BackgroundService.sync 自己的单飞去抖：设置子页已经调过一次，这里
    // 再调会叠成两次原生往返（isRunning + start/stop），而两次调用之间
    // 偏好可能又被改了——旧实现里第二个调用读到的已经是新值，纯粹是白跑。
    unawaited(BackgroundService.instance.sync(widget.store));
    setState(() {});
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _maybeAutoCheckUpdate();
    // Programmatic tab switches (e.g. the work composer arming a capture then
    // flipping to/from the viewfinder) drive homeTab directly — mirror it into
    // _tab so IndexedStack actually follows. Assignment from the nav bar sets
    // homeTab first, so this listener also fires there (idempotent).
    homeTab.addListener(_onHomeTab);
    // 进入/退出工作会话只翻 subscribedId（不是路由）：底栏的显隐必须跟着它走。
    WorkStore.instance.subscribedId.addListener(_onSubscribedIdChanged);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    homeTab.removeListener(_onHomeTab);
    WorkStore.instance.subscribedId.removeListener(_onSubscribedIdChanged);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    // 每次回前台都再拉一次冷启动点击（原生取走即清空，幂等）：热启动时
    // sessionTap 走 invokeMethod，但 Activity 重建/引擎未就绪的竞态下可能
    // 漏掉——这里兜底（契约 #5）。顺便把前台服务状态对齐（被系统杀掉后
    // 回前台能重新拉起）。
    NotificationBridge.instance.consumeInitialTap();
    BackgroundService.instance.sync(widget.store);
  }

  void _onHomeTab() {
    final i = homeTab.value;
    if (i != _tab && mounted) {
      // IndexedStack 常驻所有 tab：隐藏页里的搜索框仍是路由的 focusedChild，
      // 切 tab 前必须清掉，否则之后从其它页 push/返回会把键盘弹回搜索框。
      dismissKeyboard();
      setState(() => _tab = i);
    }
  }

  /// 返回键语义（A6）：后台活动开启且已配对时，系统返回不退出 App，而是把
  /// 任务挪到后台——连接与会话继续跑，用户下次回来仍是原界面。关闭后台
  /// 活动时保持系统默认（返回即退出）。
  ///
  /// 卡顿根因（2026-12-06 用户反馈"打开后台活动卡两秒"）：旧实现按条件
  /// **整体替换** child（后台关 → `return child;`；后台开 → `return PopScope
  /// (child: ...)`）。开关一拨，HomeScreen 下的 element 结构从
  /// `Scaffold` 变成 `PopScope > Scaffold`，类型不匹配会让整棵子树被
  /// deactivate + 重新 inflate——IndexedStack 里取景页、工作页的 State
  /// 连同相机控制器、工作 WebSocket 全部销毁重建，相机重新 initialize
  /// 正好是秒级耗时，用户看到的就是"卡两秒然后一切正常"。现在 PopScope
  /// **常驻**，只让 `canPop` 跟着偏好取值：结构永远不变，行为与旧实现
  /// 完全一致（后台关 → canPop=true，系统默认退出）。
  ///
  /// 问题 9（2026-12-07 用户反馈"从会话页按返回键，闪一下直接退出 App"）：
  /// 工作页的会话切换**不是路由**——`WorkScreen.build` 按 `subscribedId`
  /// 是否有值在 `_SessionList` / `_ChatView` 之间换 widget，全程没有
  /// `Navigator.push`，路由栈上始终只有 HomeScreen 这一个路由。会话页自带
  /// 一层 `PopScope(canPop: false)`（work_screen.dart），而 SDK 的
  /// `ModalRoute.onPopInvokedWithResult` 会**遍历调用 `_popEntries` 里每一个
  /// entry 的回调**、不区分是谁否决了 pop——于是按一次返回键，内外两层
  /// 回调**同时触发**：内层 `_leaveSession()` 退回会话列表（用户看到的
  /// "闪一下"），外层 `moveTaskToBack()` 把整个 App 挪到后台（"直接退出
  /// App"）。所以外层在会话页开着时必须**让位**：该按键已被内层消费成
  /// "退回会话列表"，外层再动就是把同一次按键用两遍。
  ///
  /// 让位依赖 `_popEntries` 的遍历顺序 = 注册顺序（`Set<PopEntry>` 为
  /// LinkedHashSet）：外层 PopScope 在 widget 树更浅处，`didChangeDependencies`
  /// 早于内层执行 → 外层注册在先、回调先跑 → 此刻内层的 `_leaveSession()`
  /// 还没把 `subscribedId` 清成 null，让位成立。顺序一旦反过来（外层后跑）
  /// 就会读到 null 而误退后台——该隐式依赖由 test/work_back_key_test.dart
  /// 固定并断言，不可只靠推理。
  Widget _wrapPopScope(Widget child) {
    final keepAlive =
        widget.store.backgroundActivityEnabled && widget.store.server != null;
    return PopScope(
      canPop: !keepAlive,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        // 会话页开着时：内层 PopScope 已把这次返回键消费为「退回会话列表」。
        // 外层必须让位——否则同一个按键会同时触发 moveTaskToBack，表现成
        // 「闪一下直接退出 App」。只读 notifier 当前值，不触发 rebuild。
        if (WorkStore.instance.subscribedId.value != null) return;
        // 返回键 = 把任务挪到后台：立刻让取景页关相机 + 停推流（requirement
        // #2）。不等 AppLifecycleState.paused——个别 ROM 上它晚到甚至不派发，
        // 摄像头会在后台继续开着。只有这条真正退后台的分支递增。
        cameraSuspendRequests.value++;
        BackgroundService.instance.moveTaskToBack();
      },
      child: child,
    );
  }

  @override
  Widget build(BuildContext context) {
    // No paired receiver → pairing flow (also covers "removed them all").
    final server = widget.store.server;
    if (server == null) {
      return PairScreen(store: widget.store, onPaired: _refresh);
    }
    final pages = [
      // keyed by active server id so switching receivers rebuilds the socket
      ViewfinderScreen(store: widget.store, key: ValueKey('view-${server.id}')),
      HistoryScreen(store: widget.store),
      SettingsScreen(store: widget.store, onChanged: _refresh),
    ];
    final destinations = [
      const NavigationDestination(icon: Icon(Icons.photo_camera), label: '取景'),
      const NavigationDestination(icon: Icon(Icons.history), label: '历史'),
      const NavigationDestination(icon: Icon(Icons.settings), label: '设置'),
    ];
    // 「工作(Beta)」mounts ONLY while the settings switch is on — in slot 1,
    // right of 取景 (user spec). The viewfinder's camera gating compares
    // homeTab against workTabIndex (never a hard-coded slot), so it follows
    // this order automatically. Toggling the switch rebuilds this screen via
    // the settings onChanged callback; when removed, IndexedStack drops its
    // State and the work socket tears down with it.
    final workBeta = widget.store.workBetaEnabled;
    workTabIndex = workBeta ? 1 : -1;
    if (workBeta) {
      pages.insert(1, WorkScreen(store: widget.store, key: const ValueKey('work')));
      destinations.insert(1, const NavigationDestination(icon: Icon(Icons.workspaces_outline), label: '工作'));
    }
    // Clamp AND write the clamped value back into homeTab: every consumer of
    // homeTab (viewfinder camera gating, work bounce-back) must see the same
    // slot the IndexedStack shows, or the global tab drifts until the next
    // nav-bar tap. The mirror listener no-ops on this write (i == _tab
    // already). Only the viewfinder listener also fires: it can't setState
    // synchronously (its init path awaits first), and any armed work-capture
    // it clears is always already null on these clamp paths (tab switches and
    // the shoot handoff consume it before they can leave us here).
    if (_tab >= pages.length) {
      _tab = pages.length - 1;
      homeTab.value = _tab;
    }
    // a bounce-back racing a beta-off rebuild can hand us -1 (workTabIndex
    // when the switch just flipped): IndexedStack would blank the whole body
    if (_tab < 0) {
      _tab = 0;
      homeTab.value = _tab;
    }
    // 会话内隐藏窄屏底栏（+60dp 给会话），宽屏 NavigationRail 不受影响。
    // build 里取最新判定并镜像给 subscribedId 监听器做翻转比较。
    final hideBottomNav = _shouldHideBottomNav;
    _hideBottomNav = hideBottomNav;
    // Wide layouts (PC / landscape window, isWideLayout): side NavigationRail
    // instead of the bottom NavigationBar. Publishes through the same
    // homeTab channel as the bar below, so tab-aware listeners (viewfinder
    // camera gating, work bounce-back) stay in sync either way.
    if (isWideLayout(
      MediaQuery.sizeOf(context).width,
      MediaQuery.sizeOf(context).height,
    )) {
      return _wrapPopScope(Scaffold(
        body: Row(
          children: [
            NavigationRail(
              selectedIndex: _tab,
              onDestinationSelected: (i) {
                homeTab.value = i; // single publish channel (see bar below)
              },
              labelType: NavigationRailLabelType.all,
              destinations: destinations
                  .map(
                    (d) => NavigationRailDestination(
                      icon: d.icon,
                      label: Text(d.label),
                    ),
                  )
                  .toList(),
            ),
            const VerticalDivider(width: 1),
            Expanded(child: IndexedStack(index: _tab, children: pages)),
          ],
        ),
      ));
    }
    return _wrapPopScope(Scaffold(
      body: IndexedStack(index: _tab, children: pages),
      // 会话内直接摘掉底栏（不做动画）：退出会话时同一处重建回原布局。
      bottomNavigationBar: hideBottomNav
          ? null
          : NavigationBar(
              selectedIndex: _tab,
              // 导航栏只保留图标:标签仍留在 NavigationDestination 里供无障碍
              // 语义使用,但视觉上隐藏;高度同步压缩,减少底部占位。
              labelBehavior: NavigationDestinationLabelBehavior.alwaysHide,
              height: 60,
              onDestinationSelected: (i) {
                // publish ONLY through homeTab: the mirror listener sets _tab (one
                // setState per tap instead of two), and tab-aware listeners
                // (viewfinder camera gating) still see the new tab before this
                // frame's rebuild because listeners run synchronously.
                homeTab.value = i;
              },
              destinations: destinations,
            ),
    ));
  }
}
