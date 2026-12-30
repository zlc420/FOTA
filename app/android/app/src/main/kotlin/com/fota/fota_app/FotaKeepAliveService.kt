package com.fota.fota_app

import android.app.ForegroundServiceStartNotAllowedException
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder

/**
 * Ultra-low-power Foreground Service that keeps FOTA's process unfrozen on
 * aggressive OEM ROMs (Honor MagicOS, MIUI, ColorOS, Android 12-15) so Dart's
 * LAN HTTP server and Cloud Relay WebSocket remain reachable in the background.
 *
 * By design, this service holds NO wake lock, NO busy loop, and NO timer.
 */
class FotaKeepAliveService : Service() {
    companion object {
        private const val CHANNEL_ID = "fota_keepalive"
        private const val CHANNEL_NAME = "FOTA 后台保活"
        private const val NOTIFICATION_ID = 49310
        private const val REQ_OPEN_MAIN = 49311
        private const val NOTIFICATION_TITLE = "FOTA 后台待命中"
        private const val NOTIFICATION_CONTENT = "保持电脑与手机随时可互传（低耗电）"

        fun start(context: Context): Boolean {
            return try {
                val appContext = context.applicationContext
                val intent = Intent(appContext, FotaKeepAliveService::class.java)
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    appContext.startForegroundService(intent)
                } else {
                    appContext.startService(intent)
                }
                true
            } catch (_: Throwable) {
                false
            }
        }

        fun stop(context: Context): Boolean {
            return try {
                val appContext = context.applicationContext
                val intent = Intent(appContext, FotaKeepAliveService::class.java)
                appContext.stopService(intent)
                true
            } catch (_: Throwable) {
                false
            }
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        ensureNotificationChannel()
        val notification = buildNotification()
        val started = startForegroundSafely(notification)
        if (!started) {
            stopSelf(startId)
        }
        // Networking runs in MainActivity's FlutterEngine; do not respawn an
        // empty foreground service if the process is killed or swiped away.
        return START_NOT_STICKY
    }

    override fun onTimeout(startId: Int, fgsType: Int) {
        // Android 15+ enforces a time limit on dataSync foreground services;
        // stop cleanly when notified to avoid a system RemoteServiceException.
        stopForegroundSafely()
        stopSelf(startId)
    }

    override fun onDestroy() {
        stopForegroundSafely()
        super.onDestroy()
    }

    private fun startForegroundSafely(notification: Notification): Boolean {
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                startForeground(
                    NOTIFICATION_ID,
                    notification,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC
                )
            } else {
                startForeground(NOTIFICATION_ID, notification)
            }
            true
        } catch (t: Throwable) {
            // Includes ForegroundServiceStartNotAllowedException (API 31+) and SecurityException.
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
                t is ForegroundServiceStartNotAllowedException
            ) {
                return false
            }
            false
        }
    }

    private fun stopForegroundSafely() {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                stopForeground(STOP_FOREGROUND_REMOVE)
            } else {
                @Suppress("DEPRECATION")
                stopForeground(true)
            }
        } catch (_: Throwable) {
            // Ignore cleanup errors when service was not promoted to foreground.
        }
    }

    private fun ensureNotificationChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
            ?: return
        val channel = NotificationChannel(
            CHANNEL_ID,
            CHANNEL_NAME,
            NotificationManager.IMPORTANCE_MIN
        ).apply {
            description = NOTIFICATION_CONTENT
            setSound(null, null)
            enableVibration(false)
            enableLights(false)
            setShowBadge(false)
        }
        nm.createNotificationChannel(channel)
    }

    private fun buildNotification(): Notification {
        val launchIntent = Intent(this, MainActivity::class.java).apply {
            addFlags(
                Intent.FLAG_ACTIVITY_NEW_TASK or
                    Intent.FLAG_ACTIVITY_SINGLE_TOP or
                    Intent.FLAG_ACTIVITY_CLEAR_TOP
            )
        }
        val piFlags = PendingIntent.FLAG_UPDATE_CURRENT or
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                PendingIntent.FLAG_IMMUTABLE
            } else {
                0
            }
        val pendingIntent = PendingIntent.getActivity(
            this,
            REQ_OPEN_MAIN,
            launchIntent,
            piFlags
        )

        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
                .setPriority(Notification.PRIORITY_MIN)
                .setSound(null)
        }

        return builder
            .setSmallIcon(R.drawable.ic_stat_fota)
            .setContentTitle(NOTIFICATION_TITLE)
            .setContentText(NOTIFICATION_CONTENT)
            .setContentIntent(pendingIntent)
            .setOngoing(true)
            .build()
    }
}
