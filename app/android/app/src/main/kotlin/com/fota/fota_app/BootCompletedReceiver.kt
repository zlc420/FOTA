package com.fota.fota_app

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build

/**
 * Handles BOOT_COMPLETED / MY_PACKAGE_REPLACED when the user opts into
 * "开机自启动". Disabled by default in AndroidManifest.xml and dynamically
 * toggled via PackageManager.setComponentEnabledSetting.
 *
 * Android 12-15 restricts background Activity / FGS launches from boot
 * receivers, so this receiver posts a silent, low-priority tap-to-resume
 * notification when permitted and guards all OS calls with try/catch.
 */
class BootCompletedReceiver : BroadcastReceiver() {
    companion object {
        const val PREFS_NAME = "fota_native_prefs"
        const val KEY_AUTO_START_ON_BOOT = "auto_start_on_boot"
        private const val CHANNEL_ID = "fota_boot_status"
        private const val NOTIFICATION_ID = 49301
        private const val REQ_LAUNCH_APP = 49302
    }

    override fun onReceive(context: Context, intent: Intent?) {
        val action = intent?.action ?: return
        if (action != Intent.ACTION_BOOT_COMPLETED &&
            action != Intent.ACTION_MY_PACKAGE_REPLACED
        ) {
            return
        }

        try {
            val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            if (!prefs.getBoolean(KEY_AUTO_START_ON_BOOT, false)) {
                return
            }

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                val granted = context.checkSelfPermission(
                    Manifest.permission.POST_NOTIFICATIONS
                ) == PackageManager.PERMISSION_GRANTED
                if (!granted) {
                    return
                }
            }

            val notificationManager =
                context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
                    ?: return

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val channel = NotificationChannel(
                    CHANNEL_ID,
                    "FOTA 启动状态",
                    NotificationManager.IMPORTANCE_LOW
                ).apply {
                    description = "设备重启后提示快速恢复 FOTA 隔空传送连接"
                    setShowBadge(false)
                }
                notificationManager.createNotificationChannel(channel)
            }

            val launchIntent = Intent(context, MainActivity::class.java).apply {
                addFlags(
                    Intent.FLAG_ACTIVITY_NEW_TASK or
                        Intent.FLAG_ACTIVITY_SINGLE_TOP or
                        Intent.FLAG_ACTIVITY_CLEAR_TOP
                )
            }
            val pendingFlags = PendingIntent.FLAG_UPDATE_CURRENT or
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                    PendingIntent.FLAG_IMMUTABLE
                } else {
                    0
                }
            val pendingIntent = PendingIntent.getActivity(
                context,
                REQ_LAUNCH_APP,
                launchIntent,
                pendingFlags
            )

            val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Notification.Builder(context, CHANNEL_ID)
            } else {
                @Suppress("DEPRECATION")
                Notification.Builder(context)
            }
            val notification = builder
                .setSmallIcon(R.mipmap.ic_launcher)
                .setContentTitle("FOTA 隔空传送")
                .setContentText("已开机就绪，点击恢复局域网发现与剪贴板同步")
                .setContentIntent(pendingIntent)
                .setAutoCancel(true)
                .build()

            notificationManager.notify(NOTIFICATION_ID, notification)
        } catch (_: Throwable) {
            // Never crash on OEM/Android 12-15 background boot restrictions.
        }
    }
}
