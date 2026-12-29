package com.lensmate.lens_mate

import android.annotation.SuppressLint
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.media.AudioAttributes
import android.media.RingtoneManager
import android.net.Uri
import android.os.Build
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat

/**
 * 通知构建、渠道与铃声工具（A6）。
 *
 * 两种通知：
 * 1. `lensmate_service` — 后台活动前台服务的常驻通知：IMPORTANCE_LOW、静音、
 *    不可滑动清除（由 startForeground 管理）；
 * 2. 会话完成提醒 — 每个铃声一个渠道（渠道的铃声创建后不可改），IMPORTANCE_HIGH
 *    + 高优先级通知；正文只含「工作区 · 会话」，不展示消息内容。
 *
 * 铃声约定（与 Dart 侧一致）：null = 系统默认；"" = 静音；其它 = 铃声 Uri。
 */
object WorkNotifications {
    /** 通知点击回传的会话 id（MainActivity 冷/热启动都读这个 extra）。 */
    const val EXTRA_SESSION_ID = "lensmate.sessionId"

    /** 前台服务通知 id（固定，避免服务重启时残留第二条常驻通知）。 */
    const val SERVICE_NOTIFICATION_ID = 0x4C41

    private const val SERVICE_CHANNEL_ID = "lensmate_service"
    private const val SESSION_CHANNEL_PREFIX = "lensmate_session_done_"

    /** 1.3.8:提问/审批提醒的独立渠道前缀与通知 tag（cardId 作通知 id）。 */
    private const val INTERACTION_CHANNEL_PREFIX = "lensmate_interaction_"
    private const val INTERACTION_NOTIFICATION_TAG = "lensmate.interaction"

    /** 1.3.8:一张审批/提问卡最长 5 分钟应答窗 + 30 分钟宽限期,通知兜底
     *  自动收走,避免 App 收不到 resolved 时通知永久残留在通知栏。 */
    private const val INTERACTION_NOTIFICATION_TIMEOUT_MS = 35 * 60 * 1000L

    /** 后台活动前台服务：低重要性、静音、不可清除。 */
    fun buildServiceNotification(context: Context): Notification {
        ensureServiceChannel(context)
        val launch = Intent(context, MainActivity::class.java)
        val pending = PendingIntent.getActivity(
            context,
            0,
            launch,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        return NotificationCompat.Builder(context, SERVICE_CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_lens)
            .setContentTitle("PhoneLens")
            .setContentText("后台保持连接")
            .setContentIntent(pending)
            .setOngoing(true)
            .setSilent(true)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .build()
    }

    /**
     * 发一条「会话已完成」通知。权限缺失（Android 13+ 未授予）时静默失败：
     * 提醒是增强能力，不能让主流程崩掉。
     */
    @SuppressLint("MissingPermission")
    fun showSessionDone(
        context: Context,
        sessionId: String,
        title: String,
        body: String,
        soundUri: String?,
    ) {
        val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val channelId = ensureSessionChannel(manager, soundUri)
        val tap = Intent(context, MainActivity::class.java).apply {
            putExtra(EXTRA_SESSION_ID, sessionId)
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        // 每个会话一个 requestCode：多会话通知的点击各自带回正确的 sessionId。
        // sessionId 为空（设置页的「发送测试提醒」）时退化为固定 0，与会话
        // 通知的 hashCode 空间不冲突。
        val requestCode = if (sessionId.isEmpty()) 0 else sessionId.hashCode()
        val pending = PendingIntent.getActivity(
            context,
            requestCode,
            tap,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val notification = NotificationCompat.Builder(context, channelId)
            .setSmallIcon(R.drawable.ic_stat_lens)
            .setContentTitle(title)
            .setContentText(body)
            .setStyle(NotificationCompat.BigTextStyle().bigText(body))
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setAutoCancel(true)
            .setContentIntent(pending)
            .build()
        try {
            NotificationManagerCompat.from(context)
                .notify(requestCode, notification)
        } catch (_: SecurityException) {
            // POST_NOTIFICATIONS 未授予：用户可在设置页「通知权限」里打开。
        }
    }

    /**
     * 1.3.8:发一条「审批/提问」通知。独立渠道「提问与审批提醒」、cardId 作
     * 通知 id（同会话多张卡互不覆盖，可精确取消）；点击仍复用 EXTRA_SESSION_ID
     * 跳回该会话（MainActivity 的 sessionTap 路径）。正文只含 「工作区 · 会话」。
     */
    @SuppressLint("MissingPermission")
    fun showInteraction(
        context: Context,
        sessionId: String,
        cardId: String,
        title: String,
        body: String,
        soundUri: String?,
    ) {
        val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val channelId = ensureInteractionChannel(manager, soundUri)
        val tap = Intent(context, MainActivity::class.java).apply {
            putExtra(EXTRA_SESSION_ID, sessionId)
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val requestCode = cardId.hashCode()
        val pending = PendingIntent.getActivity(
            context,
            requestCode,
            tap,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val notification = NotificationCompat.Builder(context, channelId)
            .setSmallIcon(R.drawable.ic_stat_lens)
            .setContentTitle(title)
            .setContentText(body)
            .setStyle(NotificationCompat.BigTextStyle().bigText(body))
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setAutoCancel(true)
            .setTimeoutAfter(INTERACTION_NOTIFICATION_TIMEOUT_MS)
            .setContentIntent(pending)
            .build()
        try {
            NotificationManagerCompat.from(context)
                .notify(INTERACTION_NOTIFICATION_TAG, requestCode, notification)
        } catch (_: SecurityException) {
            // POST_NOTIFICATIONS 未授予：用户可在设置页「通知权限」里打开。
        }
    }

    /** 1.3.8:取消一条审批/提问通知（已结算 / 超时 / 离开会话）。 */
    fun cancelInteraction(context: Context, cardId: String) {
        if (cardId.isEmpty()) return
        try {
            NotificationManagerCompat.from(context)
                .cancel(INTERACTION_NOTIFICATION_TAG, cardId.hashCode())
        } catch (_: Exception) {
            // 通知已消失/系统异常：取消失败不影响主流程
        }
    }

    /** 铃声显示名：null→系统默认，""→静音，其它→系统铃声标题（失败退化 Uri）。 */
    fun ringtoneTitle(context: Context, uri: String?): String {
        if (uri == null) return "系统默认"
        if (uri.isEmpty()) return "静音"
        return try {
            RingtoneManager.getRingtone(context, Uri.parse(uri))?.getTitle(context) ?: uri
        } catch (_: Exception) {
            uri
        }
    }

    /** 试听铃声（静音不播；默认铃声走系统默认通知音）。 */
    fun previewRingtone(context: Context, uri: String?) {
        if (uri != null && uri.isEmpty()) return
        val parsed = if (uri == null) {
            RingtoneManager.getDefaultUri(RingtoneManager.TYPE_NOTIFICATION)
        } else {
            Uri.parse(uri)
        }
        try {
            RingtoneManager.getRingtone(context, parsed)?.play()
        } catch (_: Exception) {
            // 铃声被删除/无权读取：试听失败不影响设置保存
        }
    }

    fun ensureServiceChannel(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (manager.getNotificationChannel(SERVICE_CHANNEL_ID) != null) return
        val channel = NotificationChannel(
            SERVICE_CHANNEL_ID,
            "后台运行",
            NotificationManager.IMPORTANCE_LOW,
        ).apply {
            description = "保持与电脑端连接时显示"
            setShowBadge(false)
            setSound(null, null)
        }
        manager.createNotificationChannel(channel)
    }

    /**
     * 保证当前铃声对应的渠道存在并返回其 id。渠道铃声创建后不可修改，所以
     * 每种铃声用独立渠道 id。
     *
     * 清理旧渠道时的坑：`deleteNotificationChannel` 会连带**删除该渠道上已发出
     * 的通知**。原实现每次发通知都先删掉同前缀的所有旧渠道——用户刚换铃声后
     * 再收到一条会话完成提醒，通知栏里此前已发出的提醒会一起消失。改为：只
     * 清理"当前渠道之外、且没有任何活跃通知"的旧渠道；判断不了就留着（渠道
     * 堆积只是设置页里多几项，换来通知不被吞掉更划算）。
     */
    private fun ensureSessionChannel(manager: NotificationManager, soundUri: String?): String =
        ensureChannel(
            manager,
            SESSION_CHANNEL_PREFIX,
            "会话完成提醒",
            "工作区会话完成时提醒，不展示具体内容",
            soundUri,
        )

    /** 1.3.8:提问/审批提醒独立渠道（名称/说明与「会话完成提醒」区分）。 */
    private fun ensureInteractionChannel(manager: NotificationManager, soundUri: String?): String =
        ensureChannel(
            manager,
            INTERACTION_CHANNEL_PREFIX,
            "提问与审批提醒",
            "模型提问或等待审批时提醒，不展示具体内容",
            soundUri,
        )

    /**
     * 1.3.8:通用渠道保证（会话完成 / 提问与审批共用同一套「每铃声一个渠道 +
     * 只清理无活跃通知的旧渠道」逻辑）。渠道名称/声音创建后不可改。
     */
    private fun ensureChannel(
        manager: NotificationManager,
        prefix: String,
        channelName: String,
        channelDescription: String,
        soundUri: String?,
    ): String {
        // null(系统默认)与 ""(静音)必须落在不同渠道：渠道的铃声不可改。
        val suffix = when {
            soundUri == null -> "default"
            soundUri.isEmpty() -> "silent"
            else -> Integer.toHexString(soundUri.hashCode())
        }
        val channelId = prefix + suffix
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return channelId
        if (manager.getNotificationChannel(channelId) != null) return channelId
        // 只在"要新建渠道"时才清理旧渠道：已存在就完全不动，避免每次发通知
        // 都去问一遍系统活跃通知（一次 IPC）。
        val active = try {
            manager.activeNotifications.map { it.notification.channelId }.toSet()
        } catch (_: Exception) {
            // 拿不到活跃通知列表时一律不删，宁可渠道堆积也不吞通知。
            null
        }
        if (active != null) {
            for (channel in manager.notificationChannels) {
                if (channel.id.startsWith(prefix) &&
                    channel.id != channelId &&
                    channel.id !in active
                ) {
                    manager.deleteNotificationChannel(channel.id)
                }
            }
        }
        val channel = NotificationChannel(
            channelId,
            channelName,
            NotificationManager.IMPORTANCE_HIGH,
        ).apply {
            description = channelDescription
            enableVibration(true)
            setShowBadge(true)
            if (soundUri != null && soundUri.isEmpty()) {
                setSound(null, null)
            } else {
                val sound = if (soundUri == null) {
                    RingtoneManager.getDefaultUri(RingtoneManager.TYPE_NOTIFICATION)
                } else {
                    Uri.parse(soundUri)
                }
                setSound(
                    sound,
                    AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_NOTIFICATION)
                        .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                        .build(),
                )
            }
        }
        manager.createNotificationChannel(channel)
        return channelId
    }
}
