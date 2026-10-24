package com.juicessh.juice_ssh_flutter

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Intent
import android.os.Build
import android.os.IBinder

/**
 * 会话保活前台服务。
 *
 * 真机证据（OnePlus 12 / ColorOS 16）：连上 192.168.3.3 后按 HOME，系统把进程压成
 * cached 并直接杀掉 ——
 * `OomAdjuster: App adj change ... to cached state`
 * `ActivityManager: Killing 11870:... (adj 910): stop ... due to o-stop(40)`
 * `OPM: handleAppExit ... reason=13 (OTHER KILLS BY SYSTEM)`
 * 所以"后台掉线"不是 socket 断了，是进程没了。Android 的官方解法就是把长连接期间的
 * 工作提到前台服务级别：系统不再把它当可回收的缓存进程。原版 JuiceSSH 的「保持后台」
 * 也是同一思路。
 */
class TerminalKeepAliveService : Service() {
    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            stopSelf()
            return START_NOT_STICKY
        }

        val manager = getSystemService(NotificationManager::class.java)
        createChannel(manager)

        val title = intent?.getStringExtra(EXTRA_TITLE) ?: "JuiceSSH"
        val text = intent?.getStringExtra(EXTRA_TEXT) ?: ""

        val contentIntent = PendingIntent.getActivity(
            this,
            0,
            Intent(this, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_IMMUTABLE,
        )

        val notification = Notification.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle(title)
            .setContentText(text)
            .setOngoing(true)
            .setShowWhen(false)
            .setColor(ACCENT_COLOR)
            .setContentIntent(contentIntent)
            .build()

        startForeground(NOTIFICATION_ID, notification)
        android.util.Log.i("JuiceSshKeepAlive", "foreground start title=$title text=$text")
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        android.util.Log.i("JuiceSshKeepAlive", "foreground service destroyed")
        super.onDestroy()
    }

    private fun createChannel(manager: NotificationManager) {
        val existing = manager.getNotificationChannel(CHANNEL_ID)
        if (existing != null) return
        val channel = NotificationChannel(
            CHANNEL_ID,
            "运行中的会话",
            NotificationManager.IMPORTANCE_LOW,
        ).apply {
            description = "SSH 会话在后台运行时的常驻通知"
            setShowBadge(false)
        }
        manager.createNotificationChannel(channel)
    }

    companion object {
        const val EXTRA_TITLE = "title"
        const val EXTRA_TEXT = "text"
        const val ACTION_STOP = "com.juicessh.juice_ssh_flutter.KEEP_ALIVE_STOP"

        private const val CHANNEL_ID = "session_keep_alive"
        private const val NOTIFICATION_ID = 4242
        private const val ACCENT_COLOR = 0xFFD5BA31.toInt()
    }
}
