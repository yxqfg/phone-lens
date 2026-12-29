import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../features/work/work_store.dart';
import 'api.dart';
import 'global_link.dart';

/// 系统铃声选择结果。`uri == ''` 表示静音（契约 #5）；`title` 用于设置页
/// 副标题，原生取不到标题时退化为 uri 本身。
class RingtonePick {
  final String uri;
  final String title;
  const RingtonePick({required this.uri, required this.title});
}

/// 通知原生桥（MethodChannel `lensmate/notifications`）。
///
/// - `init` 由 main 在首帧前调用一次：注册 `sessionTap` 热启动回调并让原生
///   侧建好通知渠道；
/// - `consumeInitialTap` 拉取冷启动点击（原生 getInitialTap，取走即清空）；
/// - 其余方法全部吞掉平台异常：通知是增强能力，失败不能影响 App 主流程。
class NotificationBridge {
  NotificationBridge._();

  static final NotificationBridge instance = NotificationBridge._();

  /// 与 MainActivity 的 `lensmate/notifications` 通道对齐。
  static const MethodChannel channel = MethodChannel('lensmate/notifications');

  /// 原生热启动点击通知时回调的方法名（参数 = sessionId）。
  static const String sessionTapMethod = 'sessionTap';

  /// 通知被点击时由本桥转发给 WorkNotificationService（切 tab + 订阅会话）。
  void Function(String sessionId)? onSessionTap;

  bool _initialized = false;

  Future<void> init() async {
    if (_initialized) return;
    _initialized = true;
    channel.setMethodCallHandler((call) async {
      if (call.method != sessionTapMethod) return null;
      final sid = call.arguments;
      if (sid is String && sid.isNotEmpty) onSessionTap?.call(sid);
      return null;
    });
    try {
      await channel.invokeMethod<void>('init');
    } catch (_) {}
  }

  /// 冷启动兜底：从原生取走启动 Intent 里的 sessionId（取走即清空，避免
  /// 每次回前台重复跳转）。App 每次 resumed 都调用一次（契约 #5）。
  ///
  /// 并发保护：main 的首帧回调与 HomeScreen 的 resumed 回调可能同时进来
  /// （冷启动那一帧恰好同时触发两者）。原生侧「取走即清空」意味着只有一次
  /// 调用拿得到值，但 Dart 侧若各自 await，两次调用都会走完回调路径；用
  /// 单飞（in-flight 复用）把并发合成一次即可。**不加时间窗去重**：原生
  /// 已经保证同一 sid 只给一次，时间窗反而会吞掉用户 2 秒内对同一会话的
  /// 第二次真实点击。
  Future<void>? _tapInFlight;

  Future<void> consumeInitialTap() {
    final inFlight = _tapInFlight;
    if (inFlight != null) return inFlight;
    final future = _consumeInitialTapOnce();
    _tapInFlight = future;
    return future;
  }

  Future<void> _consumeInitialTapOnce() async {
    try {
      final sid = await channel.invokeMethod<String>('getInitialTap');
      if (sid != null && sid.isNotEmpty) onSessionTap?.call(sid);
    } catch (_) {
    } finally {
      _tapInFlight = null;
    }
  }

  /// 发一条「会话已完成」通知。正文只含「工作区 · 会话」，不展示具体内容。
  Future<void> showSessionDone({
    required String sessionId,
    required String title,
    required String body,
    String? soundUri,
  }) async {
    try {
      await channel.invokeMethod<void>('showSessionDone', {
        'sessionId': sessionId,
        'title': title,
        'body': body,
        'soundUri': soundUri,
      });
    } catch (_) {}
  }

  /// 1.3.8:发一条「审批/提问」通知（独立渠道，cardId 作通知 id；正文只含
  /// 工作区 · 会话与类型，不展示问题内容）。
  Future<void> showInteraction({
    required String sessionId,
    required String cardId,
    required String title,
    required String body,
    String? soundUri,
  }) async {
    try {
      await channel.invokeMethod<void>('showInteraction', {
        'sessionId': sessionId,
        'cardId': cardId,
        'title': title,
        'body': body,
        'soundUri': soundUri,
      });
    } catch (_) {}
  }

  /// 1.3.8:取消一条审批/提问通知（已结算/超时/离开会话）。
  Future<void> cancelInteraction(String cardId) async {
    try {
      await channel.invokeMethod<void>('cancelInteraction', {'cardId': cardId});
    } catch (_) {}
  }

  /// 打开系统铃声选择器。返回 null = 用户取消；`RingtonePick.uri == ''` =
  /// 选择了静音。
  Future<RingtonePick?> pickRingtone(String? current) async {
    try {
      final raw = await channel.invokeMethod<Map<dynamic, dynamic>>(
        'pickRingtone',
        {'current': current},
      );
      if (raw == null) return null;
      final uri = raw['uri'];
      if (uri is! String) return null;
      final title = raw['title'];
      return RingtonePick(
        uri: uri,
        title: (title is String && title.isNotEmpty)
            ? title
            : fallbackRingtoneTitle(uri),
      );
    } catch (_) {
      return null;
    }
  }

  /// 试听当前铃声（null=系统默认，''=静音，其它=系统铃声 Uri）。
  Future<void> previewRingtone(String? uri) async {
    try {
      await channel.invokeMethod<void>('previewRingtone', {'uri': uri});
    } catch (_) {}
  }

  /// 铃声显示名：原生取系统铃声标题，取不到时用本地退化文案。
  Future<String> ringtoneTitle(String? uri) async {
    try {
      final title = await channel.invokeMethod<String>(
        'ringtoneTitle',
        {'uri': uri},
      );
      if (title != null && title.isNotEmpty) return title;
    } catch (_) {}
    return fallbackRingtoneTitle(uri);
  }

  /// 通知权限是否已授予（Android 13+ 的 POST_NOTIFICATIONS）。
  Future<bool> areNotificationsEnabled() async {
    try {
      return await channel.invokeMethod<bool>('areNotificationsEnabled') ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// Android 13+ 运行时申请通知权限；已授予/低版本直接返回 true。
  Future<bool> requestNotificationPermission() async {
    try {
      return await channel
              .invokeMethod<bool>('requestNotificationPermission') ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// 跳到本 App 的系统通知设置页（权限被永久拒绝时用户手动开）。
  Future<void> openNotificationSettings() async {
    try {
      await channel.invokeMethod<void>('openNotificationSettings');
    } catch (_) {}
  }

  /// 纯函数退化文案（原生不可用时也有一致的显示）。
  static String fallbackRingtoneTitle(String? uri) {
    if (uri == null) return '系统默认';
    if (uri.isEmpty) return '静音';
    return uri;
  }
}

/// 会话完成提醒服务：订阅 store 的 sessionDoneEvents，按偏好决定是否发通知，
/// 并处理通知点击跳转。
///
/// 前台抑制（契约 #5）：
/// - 默认仅后台提醒（「前台时不提醒」默认开）：App 在前台时不发；
/// - 用户关掉「前台时不提醒」后，仅当正停在该会话（work tab + subscribedId
///   命中）时才抑制——已经看着这个会话，再弹通知没有意义。
class WorkNotificationService {
  WorkNotificationService._();

  static final WorkNotificationService instance = WorkNotificationService._();

  LensStore? _store;
  StreamSubscription<WorkSessionDoneEvent>? _sub;
  StreamSubscription<WorkInteractionAlertEvent>? _alertSub;
  StreamSubscription<String>? _settledSub;
  ValueListenable<String?>? _subscribedId;

  /// 最近发过通知的 sessionId → 发出的时间。同一会话 5 秒内的重复完成事件
  /// （host 重连后重放 session_list 造成的 running 边沿抖动）只发一次，
  /// 避免通知栏里堆一串一样的「会话已完成」。
  final Map<String, DateTime> _notifiedAt = {};

  static const _dedupeWindow = Duration(seconds: 5);

  /// 1.3.8:已提醒过的审批/提问卡 id → 首次提醒时间（按 cardId 去重，覆盖
  /// 重连/订阅重放的同一张卡；随结算事件删除，最长保留 30 分钟）。
  final Map<String, DateTime> _notifiedInteractionAt = {};

  static const _interactionDedupeWindow = Duration(minutes: 30);

  /// 由 main 在首帧前调用一次。重复调用会替换旧订阅（测试也靠这一点复位）。
  void init({
    required LensStore store,
    required Stream<WorkSessionDoneEvent> events,
    required ValueListenable<String?> subscribedId,
    Stream<WorkInteractionAlertEvent>? interactionEvents,
    Stream<String>? interactionSettledEvents,
  }) {
    _store = store;
    _subscribedId = subscribedId;
    _sub?.cancel();
    _sub = events.listen(_onSessionDone);
    _alertSub?.cancel();
    _alertSub = interactionEvents?.listen(_onInteractionAlert);
    _settledSub?.cancel();
    _settledSub = interactionSettledEvents?.listen(_onInteractionSettled);
    NotificationBridge.instance.onSessionTap = openSession;
  }

  /// 测试用：取消订阅并清空回调，避免单例在用例之间串状态。
  @visibleForTesting
  void dispose() {
    _sub?.cancel();
    _sub = null;
    _alertSub?.cancel();
    _alertSub = null;
    _settledSub?.cancel();
    _settledSub = null;
    _store = null;
    _subscribedId = null;
    _notifiedAt.clear();
    _notifiedInteractionAt.clear();
    NotificationBridge.instance.onSessionTap = null;
  }

  void _onSessionDone(WorkSessionDoneEvent event) {
    final store = _store;
    if (store == null || !store.notifySessionDone) return;
    final foreground = _isForeground();
    // 后台活动关闭时退后台即断连，WorkStore 已 detach（_emitSessionDone 直接
    // 返回），本不该有事件；这里只在「非前台」路径上再兜一层——迟到帧不该在
    // 用户已经离开 App 的情况下弹通知。前台不受影响：总开关关时前台连接照旧，
    // 用户若关掉「前台时不提醒」，前台仍应正常提醒。
    if (!foreground && !store.backgroundActivityEnabled) return;
    if (shouldSuppressSessionDone(
      foreground: foreground,
      notifySilentInForeground: store.notifySilentInForeground,
      homeTab: homeTab.value,
      workTab: workTabIndex,
      subscribedId: _subscribedId?.value,
      sessionId: event.sessionId,
    )) {
      return;
    }
    final now = DateTime.now();
    final last = _notifiedAt[event.sessionId];
    if (last != null && now.difference(last) < _dedupeWindow) return;
    _notifiedAt[event.sessionId] = now;
    if (_notifiedAt.length > 64) {
      // 只保留窗口内的记录，长时间运行不至于无限增长。
      _notifiedAt.removeWhere((_, at) => now.difference(at) >= _dedupeWindow);
    }
    unawaited(
      NotificationBridge.instance.showSessionDone(
        sessionId: event.sessionId,
        title: '会话已完成',
        body: buildSessionDoneText(
          workspaceTitle: event.workspaceTitle,
          sessionTitle: event.sessionTitle,
        ),
        soundUri: store.notifySoundUri,
      ),
    );
  }

  /// 1.3.8:收到审批/提问卡（当前会话的 approval_request 或全局
  /// interaction_alert）。开关/前后台/前台静默策略与「会话完成」完全一致
  /// （「按正常设置里的那个提醒一样」），按 cardId 去重防重连重放重复响。
  void _onInteractionAlert(WorkInteractionAlertEvent event) {
    final store = _store;
    if (store == null || !store.notifySessionDone) return;
    final foreground = _isForeground();
    if (!foreground && !store.backgroundActivityEnabled) return;
    if (shouldSuppressSessionDone(
      foreground: foreground,
      notifySilentInForeground: store.notifySilentInForeground,
      homeTab: homeTab.value,
      workTab: workTabIndex,
      subscribedId: _subscribedId?.value,
      sessionId: event.sessionId,
    )) {
      return;
    }
    final now = DateTime.now();
    final last = _notifiedInteractionAt[event.cardId];
    if (last != null && now.difference(last) < _interactionDedupeWindow) return;
    _notifiedInteractionAt[event.cardId] = now;
    if (_notifiedInteractionAt.length > 256) {
      _notifiedInteractionAt.removeWhere(
        (_, at) => now.difference(at) >= _interactionDedupeWindow,
      );
    }
    unawaited(
      NotificationBridge.instance.showInteraction(
        sessionId: event.sessionId,
        cardId: event.cardId,
        title: interactionAlertTitle(event.kind),
        body: buildSessionDoneText(
          workspaceTitle: event.workspaceTitle,
          sessionTitle: event.sessionTitle,
        ),
        soundUri: store.notifySoundUri,
      ),
    );
  }

  /// 1.3.8:卡片已结算/超时/离开会话 → 取消通知（同一 cardId 只清一次也无妨，
  /// cancel 是幂等的）。
  void _onInteractionSettled(String cardId) {
    _notifiedInteractionAt.remove(cardId);
    unawaited(NotificationBridge.instance.cancelInteraction(cardId));
  }

  /// 审批/提问通知标题（纯函数）：只分类型，绝不含问题/参数内容。
  static String interactionAlertTitle(String kind) =>
      kind == 'question' ? '模型向你提问' : '等待你的审批';

  bool _isForeground() {
    try {
      final state = WidgetsBinding.instance.lifecycleState;
      return state == null || state == AppLifecycleState.resumed;
    } catch (_) {
      return true;
    }
  }

  /// 通知点击：切到工作页并订阅该会话。工作页签不存在（未启用工作）时
  /// 忽略——没有可跳转的目标。
  void openSession(String sessionId) {
    if (workTabIndex < 0) return;
    homeTab.value = workTabIndex;
    WorkStore.instance.subscribe(sessionId);
  }

  /// 通知正文（纯函数）：只含「工作区 · 会话」，绝不带消息内容。
  static String buildSessionDoneText({
    required String workspaceTitle,
    String? sessionTitle,
  }) {
    final ws = workspaceTitle.trim().isEmpty ? '未分组' : workspaceTitle.trim();
    final title = (sessionTitle ?? '').trim();
    return title.isEmpty ? '$ws · 未命名会话' : '$ws · $title';
  }
}

/// 前台抑制判定（纯函数，契约 #5）。
///
/// 后台：只要总开关开着就发（由调用方先判 notifySessionDone）；
/// 前台：默认不发（notifySilentInForeground=true）；用户关掉「前台时不提醒」
/// 后，只在"正在看这个会话"时抑制——已经看着这个会话，再弹通知没有意义。
bool shouldSuppressSessionDone({
  required bool foreground,
  required bool notifySilentInForeground,
  required int homeTab,
  required int workTab,
  required String? subscribedId,
  required String sessionId,
}) {
  if (!foreground) return false;
  if (notifySilentInForeground) return true;
  // 工作页签不存在时（workTabIndex=-1）用户不可能"正在看这个会话"，
  // 不能因为 homeTab 恰好也是 -1 就误判为抑制。
  if (workTab < 0) return false;
  return homeTab == workTab && subscribedId == sessionId;
}

/// 设置入口副标题（纯函数）：一眼看出后台活动与提醒的当前状态。
String reminderSummary(LensStore store) {
  final background =
      store.backgroundActivityEnabled ? '后台活动开启' : '后台活动关闭';
  if (!store.notifySessionDone) return '$background · 消息提醒关闭';
  // 后台活动关 = 退后台即断连，会话完成事件收不到：提醒实际上不会触发。
  if (!store.backgroundActivityEnabled) return '$background · 提醒需开启后台活动';
  final when =
      store.notifySilentInForeground ? '仅后台提醒' : '前台+后台提醒';
  return '$background · 会话完成$when';
}
