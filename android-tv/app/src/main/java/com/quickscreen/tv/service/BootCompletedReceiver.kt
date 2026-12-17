package com.quickscreen.tv.service

import android.Manifest
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import com.quickscreen.tv.MainActivity
import com.quickscreen.tv.config.QuickScreenConfigRepository

class BootCompletedReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val action = intent.action ?: return
        if (action != Intent.ACTION_BOOT_COMPLETED && action != Intent.ACTION_LOCKED_BOOT_COMPLETED) {
            return
        }
        val repo = QuickScreenConfigRepository(context.filesDir.toPath().resolve("config.json"))
        val config = runCatching { repo.loadOrCreate() }.getOrNull() ?: return
        if (!config.system.autoStartOnBoot) return

        val svcIntent = Intent(context, QuickScreenForegroundService::class.java)
        try {
            ContextCompat.startForegroundService(context, svcIntent)
        } catch (e: Exception) {
            // Android 15 (API 35) restricts starting mediaPlayback FGS directly from BOOT_COMPLETED
            // on non-managed consumer devices. Catch ForegroundServiceStartNotAllowedException
            // gracefully and surface a clickable recovery notification.
            val isRestricted = Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
                e.javaClass.name == "android.app.ForegroundServiceStartNotAllowedException"
            Log.w(TAG, "Auto-start foreground service blocked (restricted=$isRestricted): ${e.message}")
            postBootRecoveryNotification(context)
        }

        val launchIntent = Intent(context, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
        }
        runCatching { context.startActivity(launchIntent) }
            .onFailure { err ->
                Log.w(TAG, "Auto-launch MainActivity blocked on boot: ${err.message}")
                postBootRecoveryNotification(context)
            }
    }

    private fun postBootRecoveryNotification(context: Context) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            val granted = ContextCompat.checkSelfPermission(
                context,
                Manifest.permission.POST_NOTIFICATIONS,
            ) == PackageManager.PERMISSION_GRANTED
            if (!granted) {
                Log.w(TAG, "POST_NOTIFICATIONS not granted; cannot post boot recovery notification")
                return
            }
        }
        val mgr = context.getSystemService(NotificationManager::class.java) ?: return
        val channelId = "quickscreen_boot_recovery"
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            mgr.createNotificationChannel(
                NotificationChannel(
                    channelId,
                    "QuickScreen 开机启动提示",
                    NotificationManager.IMPORTANCE_HIGH,
                ),
            )
        }
        val openIntent = Intent(context, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
        }
        val piFlags = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        val pendingIntent = PendingIntent.getActivity(context, 2001, openIntent, piFlags)
        val notification = NotificationCompat.Builder(context, channelId)
            .setContentTitle("QuickScreen 待机服务需要手动启动")
            .setContentText("受 Android 15 后台限制，请点击打开 QuickScreen 恢复投屏监听")
            .setSmallIcon(android.R.drawable.ic_menu_share)
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setContentIntent(pendingIntent)
            .setAutoCancel(true)
            .build()
        runCatching { mgr.notify(2001, notification) }
    }

    companion object {
        private const val TAG = "QuickScreenBootReceiver"
    }
}
