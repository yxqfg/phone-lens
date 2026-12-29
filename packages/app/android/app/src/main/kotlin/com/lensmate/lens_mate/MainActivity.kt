package com.lensmate.lens_mate

import android.Manifest
import android.content.ActivityNotFoundException
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.ImageFormat
import android.graphics.Rect
import android.graphics.YuvImage
import android.media.RingtoneManager
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.provider.OpenableColumns
import android.provider.Settings
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File

/**
 * LensMate native JPEG encoder.
 *
 * `lensmate/jpeg.encode` turns a YUV_420_888 frame (already compacted to
 * dense Y / U / V planes on the Dart side) into a JPEG using Android's
 * system libjpeg via YuvImage — ~10-20ms per 720p frame, vs 100ms+ for the
 * pure-Dart fallback. Output stays sensor-oriented; the receiver rotates it
 * (the phone reports the rotation via the stream handshake).
 *
 * `lensmate/openwith.open` shows the system app chooser for a downloaded
 * work-directory file — see [openWithChooser] for why the open_filex plugin
 * can't be used for this.
 *
 * `lensmate/filepicker.pickFiles` opens the Storage Access Framework document
 * picker and returns name + bytes for each chosen file.
 *
 * `lensmate/notifications` (A6) owns the session-done notification: channel /
 * ringtone selection, posting, permission state and tap routing (cold start via
 * getInitialTap, warm start via `sessionTap` on the same channel).
 *
 * `lensmate/background` (A6) owns the keep-alive foreground service plus the
 * battery-optimization / vendor auto-start settings shortcuts.
 */
class MainActivity : FlutterActivity() {
    private val channelName = "lensmate/jpeg"
    private val openWithChannel = "lensmate/openwith"
    private val filePickerChannel = "lensmate/filepicker"
    private val notificationsChannelName = "lensmate/notifications"
    private val backgroundChannelName = "lensmate/background"

    /** In-flight SAF pick; one at a time (a second request supersedes the first). */
    private var pendingPick: MethodChannel.Result? = null
    private var pendingPickMultiple = false

    /** In-flight ringtone pick (system ACTION_RINGTONE_PICKER). */
    private var pendingRingtonePick: MethodChannel.Result? = null

    /** Notification tap channel; also used to push warm-start taps to Dart. */
    private var notificationsChannel: MethodChannel? = null

    /** Cold-start notification sessionId; Dart takes it via getInitialTap. */
    private var pendingSessionId: String? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // 引擎（重新）配置 = 新的 Dart isolate，之前的 dartReady 作废：它等的是
        // 那个 isolate 的 sessionTap handler，缓存的 PendingIntent 还在但没有
        // 接收方了。
        dartReady = false
        val handler = Handler(Looper.getMainLooper())
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName).setMethodCallHandler { call, result ->
            when (call.method) {
                "ping" -> result.success(true)
                "encode" -> {
                    val args = call.arguments as? Map<*, *>
                    val w = (args?.get("w") as? Number)?.toInt() ?: 0
                    val h = (args?.get("h") as? Number)?.toInt() ?: 0
                    val quality = (args?.get("quality") as? Number)?.toInt() ?: 60
                    val target = (args?.get("target") as? Number)?.toInt() ?: 0
                    val y = (args?.get("y") as? ByteArray)
                    val u = (args?.get("u") as? ByteArray)
                    val v = (args?.get("v") as? ByteArray)
                    if (w <= 0 || h <= 0 || y == null || u == null || v == null) {
                        result.error("BAD_FRAME", "invalid yuv planes", null)
                        return@setMethodCallHandler
                    }
                    handler.post {
                        try {
                            val out = encodeJpeg(w, h, quality, target, y, u, v)
                            result.success(out)
                        } catch (e: Exception) {
                            result.error("ENCODE_FAILED", e.message, null)
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, openWithChannel).setMethodCallHandler { call, result ->
            when (call.method) {
                "open" -> {
                    val args = call.arguments as? Map<*, *>
                    val path = args?.get("path") as? String
                    val mime = (args?.get("mime") as? String) ?: "*/*"
                    val file = path?.let { File(it) }
                    if (file == null || !file.exists()) {
                        result.error("NO_FILE", "file not found: $path", null)
                        return@setMethodCallHandler
                    }
                    try {
                        openWithChooser(file, mime)
                        result.success(true)
                    } catch (e: ActivityNotFoundException) {
                        result.error("NO_APP", e.message, null)
                    } catch (e: Exception) {
                        result.error("OPEN_FAILED", e.message, null)
                    }
                }
                else -> result.notImplemented()
            }
        }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, filePickerChannel).setMethodCallHandler { call, result ->
            when (call.method) {
                "pickFiles" -> {
                    if (pendingPick != null) {
                        // A previous picker is still on screen; fail the new call
                        // rather than resolve the old result with the wrong data.
                        result.error("BUSY", "a file picker is already open", null)
                        return@setMethodCallHandler
                    }
                    val args = call.arguments as? Map<*, *>
                    pendingPickMultiple = (args?.get("multiple") as? Boolean) ?: true
                    pendingPick = result
                    val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                        addCategory(Intent.CATEGORY_OPENABLE)
                        type = "*/*"
                        if (pendingPickMultiple) {
                            putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
                        }
                    }
                    try {
                        startActivityForResult(intent, REQ_PICK_FILES)
                    } catch (e: ActivityNotFoundException) {
                        pendingPick = null
                        result.error("NO_PICKER", "no document picker available: ${e.message}", null)
                    }
                }
                else -> result.notImplemented()
            }
        }

        val notifChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, notificationsChannelName)
        notificationsChannel = notifChannel
        notifChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "init" -> {
                    WorkNotifications.ensureServiceChannel(this)
                    // handler 已注册（Dart 侧先 setMethodCallHandler 再调本方法）
                    dartReady = true
                    result.success(true)
                }
                "getInitialTap" -> {
                    // 取走即清空：每次 resumed 都会再拉一次（Dart 侧兜底），
                    // 不清空会导致每次回前台都重复跳转同一会话。
                    val sid = pendingSessionId
                    pendingSessionId = null
                    result.success(sid)
                }
                "showSessionDone" -> {
                    val args = call.arguments as? Map<*, *>
                    val sid = args?.get("sessionId") as? String ?: ""
                    val title = args?.get("title") as? String ?: "会话已完成"
                    val body = args?.get("body") as? String ?: ""
                    val soundUri = args?.get("soundUri") as? String
                    WorkNotifications.showSessionDone(this, sid, title, body, soundUri)
                    result.success(true)
                }
                "showInteraction" -> {
                    val args = call.arguments as? Map<*, *>
                    val sid = args?.get("sessionId") as? String ?: ""
                    val cardId = args?.get("cardId") as? String ?: ""
                    val title = args?.get("title") as? String ?: "需要你处理"
                    val body = args?.get("body") as? String ?: ""
                    val soundUri = args?.get("soundUri") as? String
                    WorkNotifications.showInteraction(this, sid, cardId, title, body, soundUri)
                    result.success(true)
                }
                "cancelInteraction" -> {
                    val args = call.arguments as? Map<*, *>
                    val cardId = args?.get("cardId") as? String ?: ""
                    WorkNotifications.cancelInteraction(this, cardId)
                    result.success(true)
                }
                "pickRingtone" -> {
                    if (pendingRingtonePick != null) {
                        result.error("BUSY", "a ringtone picker is already open", null)
                        return@setMethodCallHandler
                    }
                    pendingRingtonePick = result
                    val args = call.arguments as? Map<*, *>
                    val current = args?.get("current") as? String
                    val intent = Intent(RingtoneManager.ACTION_RINGTONE_PICKER).apply {
                        putExtra(RingtoneManager.EXTRA_RINGTONE_TYPE, RingtoneManager.TYPE_NOTIFICATION)
                        putExtra(RingtoneManager.EXTRA_RINGTONE_SHOW_DEFAULT, true)
                        putExtra(RingtoneManager.EXTRA_RINGTONE_SHOW_SILENT, true)
                        putExtra(
                            RingtoneManager.EXTRA_RINGTONE_DEFAULT_URI,
                            RingtoneManager.getDefaultUri(RingtoneManager.TYPE_NOTIFICATION),
                        )
                        if (!current.isNullOrEmpty()) {
                            putExtra(RingtoneManager.EXTRA_RINGTONE_EXISTING_URI, Uri.parse(current))
                        }
                    }
                    try {
                        startActivityForResult(intent, REQ_PICK_RINGTONE)
                    } catch (e: ActivityNotFoundException) {
                        pendingRingtonePick = null
                        result.error("NO_PICKER", "no ringtone picker available: ${e.message}", null)
                    }
                }
                "previewRingtone" -> {
                    val args = call.arguments as? Map<*, *>
                    WorkNotifications.previewRingtone(this, args?.get("uri") as? String)
                    result.success(true)
                }
                "ringtoneTitle" -> {
                    val args = call.arguments as? Map<*, *>
                    result.success(WorkNotifications.ringtoneTitle(this, args?.get("uri") as? String))
                }
                "areNotificationsEnabled" -> result.success(
                    NotificationManagerCompat.from(this).areNotificationsEnabled(),
                )
                "requestNotificationPermission" -> {
                    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
                        result.success(true)
                        return@setMethodCallHandler
                    }
                    val granted = ContextCompat.checkSelfPermission(
                        this,
                        Manifest.permission.POST_NOTIFICATIONS,
                    ) == PackageManager.PERMISSION_GRANTED
                    if (!granted) {
                        requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), REQ_NOTIFY_PERM)
                    }
                    result.success(granted)
                }
                "openNotificationSettings" -> {
                    try {
                        startActivity(
                            Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).apply {
                                putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
                            },
                        )
                        result.success(true)
                    } catch (e: Exception) {
                        result.success(false)
                    }
                }
                else -> result.notImplemented()
            }
        }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, backgroundChannelName).setMethodCallHandler { call, result ->
            when (call.method) {
                "start" -> {
                    try {
                        ContextCompat.startForegroundService(
                            this,
                            Intent(this, WorkForegroundService::class.java),
                        )
                        result.success(true)
                    } catch (e: Exception) {
                        // Android 12+ 后台启动限制（ForegroundServiceStartNotAllowed
                        // Exception）/ 权限缺失：降级为不保活。返回 false 让 Dart
                        // 侧知道没起来（目前 Dart 忽略返回值，但保持信息完整）。
                        result.success(false)
                    }
                }
                "stop" -> {
                    stopService(Intent(this, WorkForegroundService::class.java))
                    result.success(true)
                }
                "isRunning" -> result.success(WorkForegroundService.isRunning)
                "isIgnoringBatteryOptimizations" -> {
                    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) {
                        result.success(true)
                    } else {
                        val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
                        result.success(pm.isIgnoringBatteryOptimizations(packageName))
                    }
                }
                "requestIgnoreBatteryOptimizations" -> {
                    val direct = Intent(
                        Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                        Uri.parse("package:$packageName"),
                    )
                    try {
                        startActivity(direct)
                        result.success(true)
                    } catch (e: Exception) {
                        // 部分 ROM 不认直跳：退到电池优化列表页让用户自己选。
                        try {
                            startActivity(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))
                            result.success(true)
                        } catch (e2: Exception) {
                            result.success(false)
                        }
                    }
                }
                "openAutoStartSettings" -> result.success(openAutoStartSettings())
                "moveTaskToBack" -> result.success(moveTaskToBack(true))
                else -> result.notImplemented()
            }
        }

        // 冷启动：通知点击把 sessionId 放在启动 Intent 里。走与 onNewIntent
        // 同一个入口 handleNotificationIntent（读 + removeExtra + 投递都在它
        // 里面）：dartReady 为真（Activity 重建而引擎仍在的场景）时直接推给
        // Dart，否则扣在 pendingSessionId 等 getInitialTap。旧代码在这里无条件
        // 覆写 pendingSessionId 并清 extra——Activity 重建（切深色模式 / 权限
        // 弹窗返回）时会吞掉这次点击。
        handleNotificationIntent(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        // singleTop：App 已在后台时点击通知走这里，setIntent 让后续 getIntent
        // 拿到最新 Intent，再把 sessionId 推给已就绪的 Dart 侧。
        setIntent(intent)
        handleNotificationIntent(intent)
    }

    /**
     * Dart 侧是否已注册好 `sessionTap` 回调（NotificationBridge.init 先
     * setMethodCallHandler 再调 `init`，所以这个标志为真 = handler 已就绪）。
     * 没就绪时不能只靠 invokeMethod：原生侧"发出即忘"，Dart 还没注册就发的
     * 调用会被静默丢掉，而 extra 已被 removeExtra 消费 —— 用户点通知的结果
     * 是"App 打开了但没跳到那个会话"。
     */
    private var dartReady = false

    private fun handleNotificationIntent(intent: Intent?) {
        val target = intent ?: return
        val sid = target.getStringExtra(WorkNotifications.EXTRA_SESSION_ID)
        if (sid.isNullOrEmpty()) return
        target.removeExtra(WorkNotifications.EXTRA_SESSION_ID)
        if (!dartReady) {
            // Dart 还没就绪：扣在 pendingSessionId 里留给 getInitialTap 取。
            pendingSessionId = sid
            return
        }
        // 已就绪：直接推给 Dart。这里**不**再写 pendingSessionId——否则
        // 下次回前台的 getInitialTap 兜底会把同一个会话再跳一遍（陈旧跳转）。
        notificationsChannel?.invokeMethod("sessionTap", sid)
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        when (requestCode) {
            REQ_PICK_FILES -> handleFilePickResult(resultCode, data)
            REQ_PICK_RINGTONE -> handleRingtonePickResult(resultCode, data)
            else -> super.onActivityResult(requestCode, resultCode, data)
        }
    }

    private fun handleFilePickResult(resultCode: Int, data: Intent?) {
        val result = pendingPick ?: return
        pendingPick = null
        if (resultCode != RESULT_OK || data == null) {
            result.success(emptyList<Map<String, Any>>()) // user cancelled
            return
        }
        try {
            val uris = mutableListOf<Uri>()
            val clip = data.clipData
            if (clip != null) {
                for (i in 0 until clip.itemCount) uris.add(clip.getItemAt(i).uri)
            } else {
                data.data?.let { uris.add(it) }
            }
            val out = mutableListOf<Map<String, Any>>()
            for (uri in uris) {
                val name = displayNameOf(uri) ?: "file"
                val bytes = contentResolver.openInputStream(uri)?.use { it.readBytes() } ?: continue
                out.add(mapOf("name" to name, "bytes" to bytes))
            }
            result.success(out)
        } catch (e: Exception) {
            result.error("READ_FAILED", e.message, null)
        }
    }

    private fun handleRingtonePickResult(resultCode: Int, data: Intent?) {
        val result = pendingRingtonePick ?: return
        pendingRingtonePick = null
        if (resultCode != RESULT_OK || data == null) {
            result.success(null) // 用户取消：保留原铃声
            return
        }
        val uri = pickedRingtoneUri(data)
        if (uri == null) {
            // ACTION_RINGTONE_PICKER 选择「静音」时返回 null URI。
            result.success(mapOf("uri" to "", "title" to "静音"))
        } else {
            val raw = uri.toString()
            result.success(mapOf("uri" to raw, "title" to WorkNotifications.ringtoneTitle(this, raw)))
        }
    }

    private fun pickedRingtoneUri(data: Intent): Uri? =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            data.getParcelableExtra(RingtoneManager.EXTRA_RINGTONE_PICKED_URI, Uri::class.java)
        } else {
            @Suppress("DEPRECATION")
            data.getParcelableExtra(RingtoneManager.EXTRA_RINGTONE_PICKED_URI)
        }

    /** 厂商自启动管理页：逐个尝试已知入口，最后退到应用详情页。 */
    private fun openAutoStartSettings(): Boolean {
        val candidates = listOf(
            "com.huawei.systemmanager" to "com.huawei.systemmanager.startupmgr.ui.StartupNormalAppListActivity",
            "com.huawei.systemmanager" to "com.huawei.systemmanager.optimize.process.ProtectActivity",
            "com.miui.securitycenter" to "com.miui.permcenter.autostart.AutoStartManagementActivity",
            "com.oppo.safe" to "com.oppo.safe.permission.startup.StartupAppListActivity",
            "com.coloros.safecenter" to "com.coloros.safecenter.permission.startup.StartupAppListActivity",
            "com.vivo.permissionmanager" to "com.vivo.permissionmanager.activity.BgStartUpManagerActivity",
            "com.iqoo.secure" to "com.iqoo.secure.ui.phoneoptimize.AddWhiteListActivity",
            "com.samsung.android.lool" to "com.samsung.android.sm.ui.battery.BatteryActivity",
            "com.meizu.safe" to "com.meizu.safe.permission.SmartBGActivity",
        )
        for ((pkg, cls) in candidates) {
            try {
                startActivity(Intent().setComponent(ComponentName(pkg, cls)))
                return true
            } catch (_: Exception) {
                // 该 ROM 没有这个入口 → 试下一个
            }
        }
        return try {
            startActivity(
                Intent(
                    Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                    Uri.parse("package:$packageName"),
                ),
            )
            true
        } catch (_: Exception) {
            false
        }
    }

    /** Display name for a SAF document URI (falls back to the last path segment). */
    private fun displayNameOf(uri: Uri): String? {
        contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { c ->
            if (c.moveToFirst()) {
                val idx = c.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                if (idx >= 0) return c.getString(idx)
            }
        }
        return uri.lastPathSegment
    }

    private companion object {
        const val REQ_PICK_FILES = 0x4C31
        const val REQ_PICK_RINGTONE = 0x4C33
        const val REQ_NOTIFY_PERM = 0x4C32
    }

    /**
     * ACTION_VIEW wrapped in an explicit chooser. A bare startActivity lets
     * the ROM decide, and Flyme auto-registers default apps — an untyped
     * file is silently opened by whatever it picked (a novel reader, a CAD
     * viewer) with no list shown. createChooser bypasses default-app
     * resolution on every ROM. The content URI reuses open_filex's merged
     * FileProvider (all roots exposed), so any app-private path is shareable;
     * createChooser migrates the read grant onto the chooser intent.
     */
    private fun openWithChooser(file: File, mime: String) {
        val uri = FileProvider.getUriForFile(this, "$packageName.fileProvider.com.crazecoder.openfile", file)
        val view = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, mime)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        startActivity(Intent.createChooser(view, "选择打开方式"))
    }

    /**
     * YUV→NV21→JPEG with integer downscaling: the raw sensor frame is far
     * too large for a framing preview (1080p JPEGs at q70 run 300-500KB and
     * wreck the stream), so [target] bounds the LONG edge — a scale factor
     * of 2-4 lands a 1080p stream at a crisp ~540×360 preview frame.
     */
    private fun encodeJpeg(w: Int, h: Int, quality: Int, target: Int, y: ByteArray, u: ByteArray, v: ByteArray): ByteArray {
        val uvW = (w + 1) shr 1
        val uvH = (h + 1) shr 1
        val scale = if (target > 0) maxOf(1, (maxOf(w, h) + target - 1) / target) else 1
        val dw = w / scale
        val dh = h / scale
        val duvW = (dw + 1) shr 1
        val duvH = (dh + 1) shr 1
        // NV21 layout: full Y plane, then interleaved V U (2 bytes per chroma sample).
        val nv21 = ByteArray(dw * dh + duvW * duvH * 2)
        var p = 0
        for (row in 0 until dh) {
            val sy = row * scale
            val yBase = sy * w
            for (col in 0 until dw) {
                nv21[p++] = y[yBase + col * scale]
            }
        }
        for (row in 0 until duvH) {
            val sy = row * scale
            val uvBase = sy * uvW
            for (col in 0 until duvW) {
                val i = uvBase + col * scale
                nv21[p++] = v[i]
                nv21[p++] = u[i]
            }
        }
        val image = YuvImage(nv21, ImageFormat.NV21, dw, dh, null)
        val out = ByteArrayOutputStream()
        image.compressToJpeg(Rect(0, 0, dw, dh), quality, out)
        return out.toByteArray()
    }
}
