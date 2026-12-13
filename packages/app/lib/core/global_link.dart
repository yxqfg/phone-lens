import 'package:flutter/foundation.dart';

import 'api.dart';
import 'camera_socket.dart';

/// Live connection state, shared so the settings list (which has no socket of
/// its own) can show whether the active device is really connected rather than
/// blindly marking it "active".
final ValueNotifier<LensLinkState> globalLink = ValueNotifier<LensLinkState>(LensLinkState.disconnected);

/// Index of the currently visible HomeScreen tab (0 取景；启用工作后
/// 1 工作 / 2 历史 / 3 设置，未启用则 1 历史 / 2 设置). main.dart keeps _tab
/// in sync with this notifier, so ANY code can switch tabs by assigning it.
/// IndexedStack keeps every tab alive but fires NO route or lifecycle events
/// on tab switches — the viewfinder reads this to tell "reopening the camera
/// now is visible work" from "the user is on another tab and it would only
/// stutter whatever transition is running" (the settings-subpage pop jank).
final ValueNotifier<int> homeTab = ValueNotifier<int>(0);

/// Slot of the 「工作」 tab in the current navigation bar; -1 while the beta
/// switch is off. main.dart assigns this on every rebuild; the viewfinder's
/// camera gating compares homeTab against IT (never a hard-coded index) so
/// the work tab may live in any slot without renumbering anyone.
int workTabIndex = -1;

/// One-shot handoff armed by the work composer before flipping to the
/// viewfinder ("拍一张发工作对话"): the viewfinder's shoot path consumes it,
/// routing the captured JPEG (already past the quality tier) into the work
/// chat instead of the upload queue, then the callback flips back. Cleared
/// on use, by the banner's 取消, or when the work screen disposes.
final ValueNotifier<void Function(Uint8List bytes, String name)?> pendingWorkCapture =
    ValueNotifier<void Function(Uint8List bytes, String name)?>(null);

/// 「工作(Beta)」channel state, mirrors globalLink's semantics for the work
/// websocket (settings page + work screen read it; WorkSocket writes it).
final ValueNotifier<LensLinkState> globalWorkLink = ValueNotifier<LensLinkState>(LensLinkState.disconnected);

/// 返回键把 App 挪到后台时递增。取景页监听它并立即挂起相机 + 停推流——不依赖
/// AppLifecycleState 时序（moveTaskToBack 的 paused 事件在个别 ROM 上会晚到或
/// 被吞），保证「退到桌面 = 摄像头关闭」。只有 main.dart 的 PopScope 后台分支
/// 会写它；每次 +1 都是一次新请求（值本身没有语义）。
final ValueNotifier<int> cameraSuspendRequests = ValueNotifier<int>(0);

/// Result of the latest update check (startup or manual): a newer release is
/// available. Drives the amber "有更新!" badge on Settings → 检查更新, which
/// must flip live while the settings screen is open (the startup check lands
/// seconds after the UI is already built).
final ValueNotifier<bool> globalUpdateAvailable = ValueNotifier<bool>(false);

/// App-wide theme mode — one of LensStore.themeSystem/themeLight/themeDark.
/// LensApp subscribes via ValueListenableBuilder wrapping MaterialApp (the
/// app's single theme entry: `theme:` light + `darkTheme:` dark + `themeMode:`
/// mapped from this value). The display settings subpage dual-writes it after
/// persisting (`await store.setThemeMode(v); globalThemeMode.value = v;` —
/// same convention as globalUpdateAvailable). Seeded from prefs in main()
/// before runApp; a notifier alone can't read the store at top level.
final ValueNotifier<String> globalThemeMode = ValueNotifier<String>(LensStore.themeSystem);

/// 全局壁纸（B 批）：已安装壁纸 JPEG 的绝对路径，null = 未设置。
///
/// 壁纸设置页在落盘后 dual-write（`await store.setWallpaperPath(p);
/// globalWallpaperPath.value = p;`）；main() 启动时从 prefs seed（路径不存在
/// 按 null）。只有工作会话页的 AppBackdrop 监听它画背景（其他页面不受影响）。
final ValueNotifier<String?> globalWallpaperPath = ValueNotifier<String?>(null);

/// 壁纸遮罩强度 0..0.7（默认 0.50，同 `LensStore.wallpaperDimDefault`），与
/// [globalWallpaperPath] 同一套 dual-write 约定；拖动滑条时实时写本值即可
/// 看到 AppBackdrop 的变化。初值只是 runApp 前的占位，main() 会用 store 覆盖。
final ValueNotifier<double> globalWallpaperDim =
    ValueNotifier<double>(LensStore.wallpaperDimDefault);
