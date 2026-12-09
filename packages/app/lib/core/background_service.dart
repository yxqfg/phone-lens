import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'api.dart';

/// 后台活动原生桥（Android 前台服务 + 电池优化 / 厂商自启动引导）。
///
/// 语义（契约 #4）：
/// - 开关关：离开 App（lifecycle=paused）时调用方按 [shouldDropLinksOnPause]
///   断开工作连接，取景页关闭相机 socket；
/// - 开关开：退后台保留连接，前台服务只负责"别让系统把进程回收"，取景页
///   仍只在 inactive 释放相机（不在后台偷偷取景）。
///
/// 所有原生调用都做了降级：非 Android / 原生未注册 / 系统拒绝时静默返回
/// 默认值，绝不因为"后台能力不可用"阻断 App 主流程。
class BackgroundService {
  BackgroundService._();

  /// 全局单例：设置页、main、工作页共用同一份状态。
  static final BackgroundService instance = BackgroundService._();

  /// 与 MainActivity 的 `lensmate/background` 通道对齐（方法名见原生实现）。
  static const MethodChannel channel = MethodChannel('lensmate/background');

  bool _initDone = false;

  /// 启动后调用一次：按当前偏好把前台服务同步到期望状态。
  Future<void> init(LensStore store) async {
    if (_initDone) return;
    _initDone = true;
    await sync(store);
  }

  /// 正在跑的同步；并发调用（设置子页 + main._refresh + work 页 resumed
  /// 三处都会调）复用同一个 Future，避免叠加多轮 isRunning/start 往返。
  Future<void>? _syncInFlight;

  /// 上一次同步**发出**的期望状态。原生 `start` 是异步的（startForegroundService
  /// 返回时 Service 还没 onCreate），紧接着的 sync 会看到 isRunning 仍为 false
  /// ——只看 isRunning 的话，"开→立刻关"会判定成"服务没在跑"从而**不发 stop**，
  /// 前台服务带着常驻通知一直挂着，用户关了后台活动也停不掉。
  bool? _lastRequested;

  /// 把原生前台服务同步到 store 的期望状态（设置改动 / 回到前台时调用）。
  /// 幂等：已经在跑且仍需跑就不重复 start；已经停了就什么都不做。
  ///
  /// 单飞（single-flight）：并发调用合并成一次，并且每次都在**跑之前**重新
  /// 读一遍偏好——旧实现里 main._refresh 与设置子页各发一轮，第一轮的
  /// isRunning 结果被第二轮再问一次原生，同一帧里白跑两趟。
  Future<void> sync(LensStore store) {
    final inFlight = _syncInFlight;
    if (inFlight != null) return inFlight;
    final future = _syncOnce(store);
    _syncInFlight = future;
    return future;
  }

  Future<void> _syncOnce(LensStore store) async {
    try {
      // 在原生往返之前读偏好：回调执行时用户可能已经又拨了一次开关。
      final want = store.backgroundActivityEnabled && store.server != null;
      final running = await isRunning();
      if (want) {
        // 已请求过启动就不再重复 start：服务起来前 isRunning 是 false，
        // 每次 sync 都补一次 start 会在系统里叠一串 startService。
        if (!running && _lastRequested != true) {
          await channel.invokeMethod<void>('start');
        }
      } else if (running || _lastRequested == true) {
        // running 或"我们刚请求过启动"都要发 stop：后者覆盖服务还没起来
        // 就被关掉的窗口。
        await channel.invokeMethod<void>('stop');
      }
      _lastRequested = want;
    } catch (_) {
      // 原生通道不可用（测试 / 非 Android / 系统拒绝启动）：后台能力
      // 降级为"不保活"，连接策略仍按 shouldDropLinksOnPause 执行。
    } finally {
      _syncInFlight = null;
    }
  }

  /// 前台服务是否在运行。原生缺失时返回 false。
  Future<bool> isRunning() async {
    try {
      return await channel.invokeMethod<bool>('isRunning') ?? false;
    } catch (_) {
      return false;
    }
  }

  /// 本 App 是否已获准忽略电池优化（Android 6+）。未获知时按 false 处理。
  Future<bool> isIgnoringBatteryOptimizations() async {
    try {
      return await channel.invokeMethod<bool>('isIgnoringBatteryOptimizations') ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// 弹系统"忽略电池优化"确认。返回 false = 没弹成（已降级到列表页或
  /// 系统不支持），调用方给一句提示即可。
  Future<bool> requestIgnoreBatteryOptimizations() async {
    try {
      return await channel
              .invokeMethod<bool>('requestIgnoreBatteryOptimizations') ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// 打开厂商自启动管理页（华为/小米/OPPO/vivo… 逐个尝试，最后退到应用
  /// 详情页）。没有返回值——用户是否真的放行只能在系统设置里看。
  Future<void> openAutoStartSettings() async {
    try {
      await channel.invokeMethod<void>('openAutoStartSettings');
    } catch (_) {}
  }

  /// 返回键语义：把任务挪到后台而不是退出 App（后台活动开启时）。
  Future<void> moveTaskToBack() async {
    try {
      await channel.invokeMethod<void>('moveTaskToBack');
    } catch (_) {}
  }

  /// 测试用：清掉跨用例复用的单飞 / 期望状态（单例，测试之间会串）。
  @visibleForTesting
  static void resetForTest() {
    instance._syncInFlight = null;
    instance._lastRequested = null;
    instance._initDone = false;
  }
}

/// 生命周期策略纯函数（契约 #4，供 ui 在 work_screen 的生命周期回调里用）：
/// 只有「退到后台且后台活动关闭」才需要断连；其余状态（inactive/hidden/
/// resumed/detached，或后台活动开启）一律保留连接。
bool shouldDropLinksOnPause(
  AppLifecycleState state, {
  required bool backgroundEnabled,
}) {
  if (state != AppLifecycleState.paused) return false;
  return !backgroundEnabled;
}
