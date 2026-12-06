package com.fota.fota_app

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Bundle
import android.os.Process
import android.provider.OpenableColumns
import android.system.Os
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.util.UUID
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {
    companion object {
        private const val CHANNEL_NAME = "com.fota.fota_app/platform"
        private const val MULTICAST_TAG = "fota_lan_discovery"
        private const val MAX_SHARED_TEXT_CHARS = 65536
        private const val MAX_FILE_BYTES = 20L * 1024L * 1024L // 20 MiB
        private const val REQ_PICK_FILE = 49201
    }

    private val intakeExecutor = Executors.newSingleThreadExecutor()
    private var methodChannel: MethodChannel? = null
    private var multicastLock: WifiManager.MulticastLock? = null
    private var pendingSharedText: String? = null
    private var pendingSharedFile: Map<String, Any>? = null
    private var pendingPickResult: MethodChannel.Result? = null
    private var shareGeneration: Long = 0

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
                "consumeSharedFile" -> {
                    val fileMap = pendingSharedFile
                    pendingSharedFile = null
                    result.success(fileMap)
                }
                "pickFile" -> {
                    if (pendingPickResult != null) {
                        result.error("BUSY", "File picker is already active", null)
                    } else {
                        pendingPickResult = result
                        val pickIntent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                            addCategory(Intent.CATEGORY_OPENABLE)
                            type = "*/*"
                        }
                        try {
                            @Suppress("DEPRECATION")
                            startActivityForResult(pickIntent, REQ_PICK_FILE)
                        } catch (t: Throwable) {
                            pendingPickResult = null
                            result.error("UNAVAILABLE", t.message, null)
                        }
                    }
                }
                "getDefaultReceiveDirectory" -> {
                    val dir = File(applicationContext.noBackupFilesDir, "received_files")
                    result.success(dir.absolutePath)
                }
                else -> result.notImplemented()
            }
        }

        // If an async share-stream copy finished before Flutter attached its channel,
        // notify Dart once the channel is ready.
        if (pendingSharedFile != null) {
            channel.invokeMethod("onSharedFileAvailable", null)
        }
    }

    @Deprecated("Deprecated in Android Activity, used by FlutterActivity plugin bridge")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != REQ_PICK_FILE) return

        val callback = pendingPickResult
        pendingPickResult = null
        if (callback == null) return

        val uri = if (resultCode == Activity.RESULT_OK) data?.data else null
        if (uri == null) {
            callback.success(null)
            return
        }

        intakeExecutor.execute {
            val copied = copyExternalContentUriSafely(uri, "picked_intake")
            runOnUiThread {
                callback.success(copied)
            }
        }
    }

    private fun captureSendIntent(incoming: Intent?, notifyFlutter: Boolean) {
        if (incoming == null || incoming.action != Intent.ACTION_SEND) return
        val mime = incoming.type ?: ""

        // 1. Prefer EXTRA_STREAM when sharing an image or binary file:
        val streamUri = extractStreamUri(incoming)
        incoming.removeExtra(Intent.EXTRA_STREAM)
        if (streamUri != null) {
            incoming.removeExtra(Intent.EXTRA_TEXT)
            val gen = ++shareGeneration
            intakeExecutor.execute {
                val copied = copyExternalContentUriSafely(streamUri, "shared_intake", mime)
                if (copied != null) {
                    runOnUiThread {
                        if (gen == shareGeneration && !isDestroyed) {
                            pendingSharedFile = copied
                            if (notifyFlutter || methodChannel != null) {
                                methodChannel?.invokeMethod("onSharedFileAvailable", null)
                            }
                        }
                    }
                }
            }
            return
        }

        // 2. Otherwise handle plain text sharing:
        if (!mime.startsWith("text/", ignoreCase = true)) return
        val rawText = incoming.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString()
        incoming.removeExtra(Intent.EXTRA_TEXT)
        if (rawText.isNullOrBlank()) return

        pendingSharedText = truncateUtf16Safe(rawText, MAX_SHARED_TEXT_CHARS)
        if (notifyFlutter) {
            methodChannel?.invokeMethod("onSharedTextAvailable", null)
        }
    }

    private fun extractStreamUri(intent: Intent): Uri? {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
        } else {
            @Suppress("DEPRECATION")
            intent.getParcelableExtra(Intent.EXTRA_STREAM)
        }
    }

    /**
     * Copies an external `content://` URI into a bounded private cache file while strictly
     * blocking Confused-Deputy attacks against FOTA's own private UID/data directory.
     */
    private fun copyExternalContentUriSafely(
        uri: Uri,
        subdirName: String,
        fallbackMime: String? = null
    ): Map<String, Any>? {
        if (!"content".equals(uri.scheme, ignoreCase = true)) {
            return null
        }
        val authority = uri.authority ?: ""
        if (authority.startsWith(packageName, ignoreCase = true)) {
            return null
        }

        return try {
            val resolver = applicationContext.contentResolver
            val resolvedMime = resolver.getType(uri) ?: fallbackMime ?: "application/octet-stream"
            val displayName = queryDisplayName(uri) ?: "shared_file"

            resolver.openFileDescriptor(uri, "r")?.use { pfd ->
                val stat = Os.fstat(pfd.fileDescriptor)
                // Kernel-level UID check: reject any FD owned by FOTA's own app UID!
                if (stat.st_uid == Process.myUid()) {
                    return null
                }
                if (stat.st_size > MAX_FILE_BYTES) {
                    return null
                }
                val realPath = runCatching { Os.readlink("/proc/self/fd/${pfd.fd}") }.getOrNull()
                val appDataPath = applicationInfo.dataDir
                if (realPath != null &&
                    (realPath.startsWith(appDataPath) ||
                        realPath.contains("/$packageName/"))
                ) {
                    return null
                }

                val intakeDir = File(applicationContext.cacheDir, subdirName)
                if (!intakeDir.exists()) {
                    intakeDir.mkdirs()
                }
                // Prune older intake files while preserving recent in-flight transfers:
                intakeDir.listFiles()
                    ?.sortedByDescending { it.lastModified() }
                    ?.drop(3)
                    ?.forEach { runCatching { it.delete() } }

                val tempFile = File(intakeDir, "intake_${UUID.randomUUID()}.tmp")
                var totalRead = 0L
                FileInputStream(pfd.fileDescriptor).use { input ->
                    FileOutputStream(tempFile).use { output ->
                        val buf = ByteArray(64 * 1024)
                        while (true) {
                            val n = input.read(buf)
                            if (n <= 0) break
                            totalRead += n
                            if (totalRead > MAX_FILE_BYTES) {
                                runCatching { tempFile.delete() }
                                return null
                            }
                            output.write(buf, 0, n)
                        }
                        output.fd.sync()
                    }
                }

                mapOf(
                    "path" to tempFile.absolutePath,
                    "name" to displayName,
                    "size" to totalRead,
                    "mimeType" to resolvedMime
                )
            }
        } catch (_: Throwable) {
            null
        }
    }

    private fun queryDisplayName(uri: Uri): String? {
        return try {
            applicationContext.contentResolver.query(
                uri,
                arrayOf(OpenableColumns.DISPLAY_NAME),
                null,
                null,
                null
            )?.use { cursor ->
                if (cursor.moveToFirst()) {
                    val idx = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                    if (idx >= 0) cursor.getString(idx) else null
                } else {
                    null
                }
            }
        } catch (_: Throwable) {
            null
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
        shareGeneration++
        methodChannel?.setMethodCallHandler(null)
        methodChannel = null
        pendingPickResult = null
        releaseMulticast()
        intakeExecutor.shutdownNow()
        super.onDestroy()
    }
}
