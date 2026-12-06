package com.fota.fota_app

import android.content.Context
import android.content.Intent
import android.net.wifi.WifiManager
import android.os.Bundle
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    companion object {
        private const val CHANNEL_NAME = "com.fota.fota_app/platform"
        private const val MULTICAST_TAG = "fota_lan_discovery"
        private const val MAX_SHARED_TEXT_CHARS = 65536
    }

    private var methodChannel: MethodChannel? = null
    private var multicastLock: WifiManager.MulticastLock? = null
    private var pendingSharedText: String? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        captureSendIntent(intent, notifyFlutter = false)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        captureSendIntent(intent, notifyFlutter = true)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL_NAME)
        methodChannel = channel

        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "acquireMulticastLock" -> {
                    result.success(acquireMulticast())
                }
                "releaseMulticastLock" -> {
                    releaseMulticast()
                    result.success(true)
                }
                "consumeSharedText" -> {
                    val text = pendingSharedText
                    pendingSharedText = null
                    result.success(text)
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun captureSendIntent(incoming: Intent?, notifyFlutter: Boolean) {
        if (incoming == null) return
        if (incoming.action != Intent.ACTION_SEND) return
        val mime = incoming.type ?: return
        if (!mime.startsWith("text/", ignoreCase = true)) return

        val rawText = incoming.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString()
        incoming.removeExtra(Intent.EXTRA_TEXT)
        if (rawText.isNullOrBlank()) return

        pendingSharedText = truncateUtf16Safe(rawText, MAX_SHARED_TEXT_CHARS)

        if (notifyFlutter) {
            methodChannel?.invokeMethod("onSharedTextAvailable", null)
        }
    }

    private fun truncateUtf16Safe(text: String, maxChars: Int): String {
        if (text.length <= maxChars) return text
        val end = if (maxChars > 0 && Character.isHighSurrogate(text[maxChars - 1])) {
            maxChars - 1
        } else {
            maxChars
        }
        return text.substring(0, end)
    }

    private fun acquireMulticast(): Boolean {
        return try {
            val wifiManager = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
                ?: return false
            val lock = multicastLock ?: wifiManager.createMulticastLock(MULTICAST_TAG).apply {
                setReferenceCounted(false)
                multicastLock = this
            }
            if (!lock.isHeld) {
                lock.acquire()
            }
            true
        } catch (_: Throwable) {
            false
        }
    }

    private fun releaseMulticast() {
        try {
            multicastLock?.let {
                if (it.isHeld) {
                    it.release()
                }
            }
        } catch (_: Throwable) {
            // Ignore release errors during teardown.
        }
    }

    override fun onDestroy() {
        methodChannel?.setMethodCallHandler(null)
        methodChannel = null
        releaseMulticast()
        super.onDestroy()
    }
}
