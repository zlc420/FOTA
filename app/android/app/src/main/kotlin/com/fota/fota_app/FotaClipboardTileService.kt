package com.fota.fota_app

import android.app.PendingIntent
import android.content.Intent
import android.os.Build
import android.service.quicksettings.Tile
import android.service.quicksettings.TileService

/**
 * Android Quick Settings Tile ("FOTA 发剪贴板") that surfaces FOTA with focus
 * so Android 10+ allows reading the clipboard and opening the target-device
 * picker sheet in a single tap from the notification shade.
 */
class FotaClipboardTileService : TileService() {
    companion object {
        private const val REQ_QUICK_TILE_CLIPBOARD = 49210
    }

    override fun onStartListening() {
        super.onStartListening()
        qsTile?.let { tile ->
            tile.label = "FOTA 发剪贴板"
            tile.state = Tile.STATE_INACTIVE
            tile.updateTile()
        }
    }

    override fun onClick() {
        super.onClick()
        if (isLocked) {
            unlockAndRun { launchClipboardQuickSend() }
        } else {
            launchClipboardQuickSend()
        }
    }

    private fun launchClipboardQuickSend() {
        val intent = Intent(this, MainActivity::class.java).apply {
            putExtra(MainActivity.EXTRA_QUICK_SEND_CLIPBOARD, true)
            addFlags(
                Intent.FLAG_ACTIVITY_NEW_TASK or
                    Intent.FLAG_ACTIVITY_SINGLE_TOP or
                    Intent.FLAG_ACTIVITY_CLEAR_TOP
            )
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            val pendingIntent = PendingIntent.getActivity(
                this,
                REQ_QUICK_TILE_CLIPBOARD,
                intent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )
            startActivityAndCollapse(pendingIntent)
        } else {
            @Suppress("DEPRECATION")
            startActivityAndCollapse(intent)
        }
    }
}
