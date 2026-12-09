package com.lensmate.lens_mate

import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder

/**
 * 后台活动(A6)前台服务：只做"保活"，不做业务。
 *
 * 工作页 WebSocket、上传队列、通知路由都在 Flutter 引擎里；Android 在后台
 * 会冻结/回收没有前台服务的进程，所以用户开启「后台活动」后由这里挂一条
 * 低重要性常驻通知，把进程留在后台。停止由 Dart 侧 `stop` 或用户划掉任务
 * （stopWithTask）触发。
 */
class WorkForegroundService : Service() {
    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        isRunning = true
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        // onCreate→onStartCommand 走的是主线程，startForeground 必须在 5 秒内
        // 调用。建渠道 + 建通知本身是纯内存操作，但渠道查询/创建会跨进程到
        // system_server，冷启动时可能被拖到几百毫秒——用 try/catch 包住，
        // 绝不让它变成 ANR 或 ForegroundServiceDidNotStartInTimeException。
        val notification = try {
            WorkNotifications.buildServiceNotification(this)
        } catch (_: Exception) {
            isRunning = false
            stopSelf()
            return START_NOT_STICKY
        }
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                // Android 10+ 起带类型启动；Android 14+ 强制要求类型与清单一致。
                // 类型必须与 AndroidManifest 的 foregroundServiceType 一致
                // （connectedDevice），否则 Android 14+ 直接抛
                // MissingForegroundServiceTypeException。
                startForeground(
                    WorkNotifications.SERVICE_NOTIFICATION_ID,
                    notification,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE,
                )
            } else {
                startForeground(WorkNotifications.SERVICE_NOTIFICATION_ID, notification)
            }
            // Android 13+ 未授予 POST_NOTIFICATIONS 时 startForeground 不会崩，
            // 但通知不显示——保活效果仍在（进程优先级已提升），只是用户看不到
            // 常驻通知。这是系统预期行为，不做额外处理。
        } catch (_: Exception) {
            // Android 12+ 后台启动限制（ForegroundServiceStartNotAllowedException）
            // / 权限被撤销（SecurityException）：起不来就体面退出，不把 App
            // 进程一起拖崩。
            isRunning = false
            stopSelf()
            return START_NOT_STICKY
        }
        // 刻意保持 START_NOT_STICKY：进程被回收后系统若自动重启本服务，Flutter
        // 引擎并不会跟着起来——结果是一条用户点不动、也停不掉的"僵尸"常驻
        // 通知。真正的恢复路径是 Dart 侧：HomeScreen 每次 resumed 都会
        // BackgroundService.sync(store)，回前台即重新拉起（幂等）。
        // 用户主动划掉任务（stopWithTask=true）时系统同样不重启，符合预期。
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        isRunning = false
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                stopForeground(STOP_FOREGROUND_REMOVE)
            } else {
                @Suppress("DEPRECATION")
                stopForeground(true)
            }
        } catch (_: Exception) {
            // 服务已被系统回收：无需再处理通知
        }
        super.onDestroy()
    }

    companion object {
        /** 供 `lensmate/background.isRunning` 查询；进程内唯一。 */
        @Volatile
        var isRunning: Boolean = false
            private set
    }
}
