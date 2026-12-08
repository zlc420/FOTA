package com.fota.fota_app

import android.Manifest
import android.app.Activity
import android.app.StatusBarManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.drawable.Icon
import android.net.Uri
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Bundle
import android.os.Process
import android.provider.OpenableColumns
import android.provider.Settings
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
        private const val MAX_BATCH_FILES = 20
        private const val REQ_PICK_FILE = 49201
        private const val REQ_EXPORT_FILE = 49202
        private const val REQ_POST_NOTIFICATIONS = 49203
        const val EXTRA_QUICK_SEND_CLIPBOARD = "com.fota.fota_app.EXTRA_QUICK_SEND_CLIPBOARD"
    }

    private val intakeExecutor = Executors.newSingleThreadExecutor()
    private var methodChannel: MethodChannel? = null
    private var multicastLock: WifiManager.MulticastLock? = null
    private var pendingSharedText: String? = null
    private val pendingSharedFiles = ArrayDeque<Map<String, Any>>()
    private var pendingShareRejectionReason: String? = null
    private var pendingQuickTileClipboard: Boolean = false
    private var pendingAutoStartResult: MethodChannel.Result? = null
    private var pendingPickResult: MethodChannel.Result? = null
    private var pendingExportResult: MethodChannel.Result? = null
    private var pendingExportSourceFile: File? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // Share intents are now auto-sent, so never replay one when the activity
        // is merely recreated (config/process restore) or relaunched from Recents.
        val launchedFromHistory =
            ((intent?.flags ?: 0) and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY) != 0
        if (savedInstanceState == null && !launchedFromHistory) {
            captureQuickTileIntent(intent)
            captureSendIntent(intent, notifyFlutter = false)
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        captureQuickTileIntent(intent)
        dispatchPendingQuickTileIfReady()
        captureSendIntent(intent, notifyFlutter = true)
    }

    /**
     * Android 10+ only lets the focused foreground app read the clipboard, so
     * Flutter is notified whenever FOTA's window gains focus to check for newly
     * copied text and synchronize it to paired devices.
     */
    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) {
            methodChannel?.invokeMethod("onWindowFocused", null)
            dispatchPendingQuickTileIfReady()
        }
    }

    private fun captureQuickTileIntent(incoming: Intent?) {
        if (incoming == null) return
        if (incoming.getBooleanExtra(EXTRA_QUICK_SEND_CLIPBOARD, false)) {
            incoming.removeExtra(EXTRA_QUICK_SEND_CLIPBOARD)
            pendingQuickTileClipboard = true
        }
    }

    private fun dispatchPendingQuickTileIfReady() {
        val ch = methodChannel ?: return
        if (!pendingQuickTileClipboard || !hasWindowFocus()) return
        pendingQuickTileClipboard = false
        ch.invokeMethod("onQuickTileClipboardSend", null)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL_NAME)
        methodChannel = channel

        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "getNativeDeviceName" -> {
                    result.success(resolveAndroidDeviceName())
                }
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
                    val next = if (pendingSharedFiles.isEmpty()) null else pendingSharedFiles.removeFirst()
                    result.success(next)
                }
                "consumeSharedFiles" -> {
                    val batch = ArrayList<Map<String, Any>>(pendingSharedFiles)
                    pendingSharedFiles.clear()
                    result.success(batch)
                }
                "showMainWindow" -> {
                    result.success(true)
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
                "exportReceivedFile" -> {
                    if (pendingExportResult != null) {
                        result.error("BUSY", "Export dialog is already active", null)
                        return@setMethodCallHandler
                    }
                    val rawPath = call.argument<String>("sourcePath")
                    val suggestedName = call.argument<String>("suggestedName") ?: "received_file"
                    val mimeType = call.argument<String>("mimeType") ?: "application/octet-stream"
                    if (rawPath.isNullOrBlank()) {
                        result.success(false)
                        return@setMethodCallHandler
                    }

                    val validatedSource = validateReceivedFileForExport(rawPath)
                    if (validatedSource == null) {
                        result.success(false)
                        return@setMethodCallHandler
                    }

                    pendingExportResult = result
                    pendingExportSourceFile = validatedSource
                    val createIntent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                        addCategory(Intent.CATEGORY_OPENABLE)
                        type = mimeType
                        putExtra(Intent.EXTRA_TITLE, suggestedName)
                    }
                    try {
                        @Suppress("DEPRECATION")
                        startActivityForResult(createIntent, REQ_EXPORT_FILE)
                    } catch (_: Throwable) {
                        pendingExportResult = null
                        pendingExportSourceFile = null
                        result.success(false)
                    }
                }
                "getDefaultReceiveDirectory" -> {
                    val dir = File(applicationContext.noBackupFilesDir, "received_files")
                    result.success(dir.absolutePath)
                }
                "listReceivedFiles" -> {
                    intakeExecutor.execute {
                        val entries = listReceivedFilesSafely()
                        runOnUiThread {
                            result.success(entries)
                        }
                    }
                }
                "deleteReceivedFile" -> {
                    val rawPath = call.argument<String>("sourcePath")
                    if (rawPath.isNullOrBlank()) {
                        result.success(false)
                        return@setMethodCallHandler
                    }
                    intakeExecutor.execute {
                        val deleted = runCatching {
                            val target = validateReceivedFileForExport(rawPath)
                            target != null && target.delete()
                        }.getOrDefault(false)
                        runOnUiThread {
                            result.success(deleted)
                        }
                    }
                }
                "consumePendingQuickTileClipboard" -> {
                    if (pendingQuickTileClipboard && hasWindowFocus()) {
                        pendingQuickTileClipboard = false
                        result.success(true)
                    } else {
                        result.success(false)
                    }
                }
                "requestAddQuickSettingsTile" -> {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                        try {
                            val statusBarManager =
                                getSystemService(StatusBarManager::class.java)
                            if (statusBarManager == null) {
                                result.success(false)
                                return@setMethodCallHandler
                            }
                            statusBarManager.requestAddTileService(
                                ComponentName(this, FotaClipboardTileService::class.java),
                                "FOTA 发剪贴板",
                                Icon.createWithResource(this, R.mipmap.ic_launcher),
                                mainExecutor
                            ) { _ ->
                                // System dialog handles the user's confirmation.
                            }
                            result.success(true)
                        } catch (_: Throwable) {
                            result.success(false)
                        }
                    } else {
                        result.success(false)
                    }
                }
                "openAppAutoStartSettings" -> {
                    try {
                        val settingsIntent = Intent(
                            Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                            Uri.fromParts("package", packageName, null)
                        ).apply {
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        }
                        startActivity(settingsIntent)
                        result.success(true)
                    } catch (_: Throwable) {
                        result.success(false)
                    }
                }
                "configureAutoStart" -> {
                    val enabled = call.argument<Boolean>("enabled") ?: false
                    val requestPermission = call.argument<Boolean>("requestPermission") ?: false
                    handleConfigureAutoStart(enabled, requestPermission, result)
                }
                else -> result.notImplemented()
            }
        }

        if (pendingSharedFiles.isNotEmpty()) {
            channel.invokeMethod("onSharedFileAvailable", null)
        }
        val rejection = pendingShareRejectionReason
        if (rejection != null) {
            pendingShareRejectionReason = null
            channel.invokeMethod("onShareIntakeRejected", rejection)
        }
        dispatchPendingQuickTileIfReady()
    }

    private fun handleConfigureAutoStart(
        enabled: Boolean,
        requestPermission: Boolean,
        result: MethodChannel.Result
    ) {
        if (!enabled) {
            pendingAutoStartResult?.let { prev ->
                pendingAutoStartResult = null
                prev.success(false)
            }
            result.success(configureAndroidAutoStart(false))
            return
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            val granted = checkSelfPermission(
                Manifest.permission.POST_NOTIFICATIONS
            ) == PackageManager.PERMISSION_GRANTED
            if (granted) {
                pendingAutoStartResult?.let { prev ->
                    pendingAutoStartResult = null
                    prev.success(false)
                }
                result.success(configureAndroidAutoStart(true))
                return
            }
            if (requestPermission) {
                pendingAutoStartResult?.let { prev ->
                    pendingAutoStartResult = null
                    prev.success(false)
                }
                pendingAutoStartResult = result
                try {
                    requestPermissions(
                        arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                        REQ_POST_NOTIFICATIONS
                    )
                } catch (_: Throwable) {
                    pendingAutoStartResult = null
                    configureAndroidAutoStart(false)
                    result.success(false)
                }
                return
            }
            configureAndroidAutoStart(false)
            result.success(false)
            return
        }

        result.success(configureAndroidAutoStart(true))
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == REQ_POST_NOTIFICATIONS) {
            val callback = pendingAutoStartResult
            pendingAutoStartResult = null
            val granted = grantResults.isNotEmpty() &&
                grantResults[0] == PackageManager.PERMISSION_GRANTED
            if (granted) {
                val ok = configureAndroidAutoStart(true)
                callback?.success(ok)
            } else {
                configureAndroidAutoStart(false)
                callback?.success(false)
            }
        }
    }

    private fun configureAndroidAutoStart(enabled: Boolean): Boolean {
        return try {
            val prefs = applicationContext.getSharedPreferences(
                BootCompletedReceiver.PREFS_NAME,
                Context.MODE_PRIVATE
            )
            prefs.edit()
                .putBoolean(BootCompletedReceiver.KEY_AUTO_START_ON_BOOT, enabled)
                .apply()
            val component = ComponentName(
                applicationContext,
                BootCompletedReceiver::class.java
            )
            val state = if (enabled) {
                PackageManager.COMPONENT_ENABLED_STATE_ENABLED
            } else {
                PackageManager.COMPONENT_ENABLED_STATE_DISABLED
            }
            applicationContext.packageManager.setComponentEnabledSetting(
                component,
                state,
                PackageManager.DONT_KILL_APP
            )
            true
        } catch (_: Throwable) {
            false
        }
    }

    private fun listReceivedFilesSafely(): List<Map<String, Any>> {
        return try {
            val rawDir = File(applicationContext.noBackupFilesDir, "received_files")
            if (!rawDir.exists() || !rawDir.isDirectory) {
                return emptyList()
            }
            val baseDir = rawDir.canonicalFile
            val basePrefix = baseDir.path + File.separator
            val items = rawDir.listFiles().orEmpty()
                .mapNotNull { entry ->
                    val name = entry.name
                    if (name.isNullOrEmpty() || name.startsWith(".")) {
                        return@mapNotNull null
                    }
                    val canonical = runCatching { entry.canonicalFile }.getOrNull()
                        ?: return@mapNotNull null
                    if (!canonical.path.startsWith(basePrefix) ||
                        canonical.parentFile?.path != baseDir.path ||
                        !canonical.isFile
                    ) {
                        return@mapNotNull null
                    }
                    mapOf<String, Any>(
                        "name" to canonical.name,
                        "path" to canonical.path,
                        "size" to canonical.length(),
                        "modifiedMs" to canonical.lastModified()
                    )
                }
                .sortedWith(
                    compareByDescending<Map<String, Any>> { it["modifiedMs"] as Long }
                        .thenBy { it["name"] as String }
                )
            items
        } catch (_: Throwable) {
            emptyList()
        }
    }

    private fun validateReceivedFileForExport(rawPath: String): File? {
        return try {
            val baseDir = File(applicationContext.noBackupFilesDir, "received_files").canonicalFile
            val candidate = File(rawPath).canonicalFile
            val basePrefix = baseDir.path + File.separator
            if (!candidate.path.startsWith(basePrefix) || candidate.parentFile?.path != baseDir.path) {
                null
            } else if (!candidate.exists() || !candidate.isFile) {
                null
            } else {
                candidate
            }
        } catch (_: Throwable) {
            null
        }
    }

    @Deprecated("Deprecated in Android Activity, used by FlutterActivity plugin bridge")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == REQ_PICK_FILE) {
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
            return
        }

        if (requestCode == REQ_EXPORT_FILE) {
            val callback = pendingExportResult
            val sourceFile = pendingExportSourceFile
            pendingExportResult = null
            pendingExportSourceFile = null
            if (callback == null) return

            val destUri = if (resultCode == Activity.RESULT_OK) data?.data else null
            if (destUri == null || sourceFile == null) {
                callback.success(false)
                return
            }

            intakeExecutor.execute {
                val exported = exportToContentUriSafely(sourceFile, destUri)
                runOnUiThread {
                    callback.success(exported)
                }
            }
        }
    }

    private fun isTrustedExternalContentUri(uri: Uri): Boolean {
        if (!"content".equals(uri.scheme, ignoreCase = true)) {
            return false
        }
        val rawAuthority = uri.authority ?: return false
        val providerAuthority = rawAuthority.substringAfterLast('@')
        if (providerAuthority.isEmpty() ||
            providerAuthority.startsWith(packageName, ignoreCase = true)
        ) {
            return false
        }
        val providerInfo = runCatching {
            @Suppress("DEPRECATION")
            applicationContext.packageManager.resolveContentProvider(providerAuthority, 0)
        }.getOrNull()
        if (providerInfo?.applicationInfo?.uid == Process.myUid()) {
            return false
        }
        return true
    }

    private fun exportToContentUriSafely(sourceFile: File, destUri: Uri): Boolean {
        if (!isTrustedExternalContentUri(destUri)) {
            return false
        }
        return try {
            val resolver = applicationContext.contentResolver
            val stream = runCatching { resolver.openOutputStream(destUri, "wt") }.getOrNull()
                ?: resolver.openOutputStream(destUri, "w")
            stream?.use { out ->
                FileInputStream(sourceFile).use { input ->
                    val buf = ByteArray(64 * 1024)
                    while (true) {
                        val n = input.read(buf)
                        if (n <= 0) break
                        out.write(buf, 0, n)
                    }
                    out.flush()
                }
                true
            } ?: false
        } catch (_: Throwable) {
            false
        }
    }

    private fun captureSendIntent(incoming: Intent?, notifyFlutter: Boolean) {
        if (incoming == null) return
        val action = incoming.action
        if (action != Intent.ACTION_SEND && action != Intent.ACTION_SEND_MULTIPLE) {
            return
        }
        val mime = incoming.type ?: ""

        // 1. Prefer EXTRA_STREAM (single or multi-file share of any MIME type):
        val rawUris = if (action == Intent.ACTION_SEND_MULTIPLE) {
            extractStreamUris(incoming)
        } else {
            extractStreamUri(incoming)?.let { listOf(it) } ?: emptyList()
        }
        incoming.removeExtra(Intent.EXTRA_STREAM)
        if (rawUris.isNotEmpty()) {
            incoming.removeExtra(Intent.EXTRA_TEXT)
            val cappedUris = rawUris.take(MAX_BATCH_FILES)
            val truncatedCount = (rawUris.size - cappedUris.size).coerceAtLeast(0)
            intakeExecutor.execute {
                val copiedBatch = ArrayList<Map<String, Any>>(cappedUris.size)
                var rejectedCount = 0
                for (uri in cappedUris) {
                    val copied = copyExternalContentUriSafely(uri, "shared_intake", mime)
                    if (copied != null) {
                        copiedBatch.add(copied)
                    } else {
                        rejectedCount++
                    }
                }
                runOnUiThread {
                    if (isDestroyed) return@runOnUiThread
                    if (copiedBatch.isNotEmpty()) {
                        for (item in copiedBatch) {
                            while (pendingSharedFiles.size >= MAX_BATCH_FILES) {
                                pendingSharedFiles.removeFirst()
                            }
                            pendingSharedFiles.addLast(item)
                        }
                        if (notifyFlutter || methodChannel != null) {
                            methodChannel?.invokeMethod("onSharedFileAvailable", null)
                        }
                    }
                    if (rejectedCount > 0 || truncatedCount > 0) {
                        val msg = buildString {
                            if (rejectedCount > 0) {
                                append("${rejectedCount} 个文件超过 20 MB 上限或无法读取")
                            }
                            if (truncatedCount > 0) {
                                if (isNotEmpty()) append("；")
                                append("单次最多同时分享 ${MAX_BATCH_FILES} 个文件")
                            }
                        }
                        val ch = methodChannel
                        if (ch != null) {
                            ch.invokeMethod("onShareIntakeRejected", msg)
                        } else {
                            pendingShareRejectionReason = msg
                        }
                    }
                }
            }
            return
        }

        // 2. Otherwise handle shared text/link from any app (even if mime is */*):
        if (action != Intent.ACTION_SEND) return
        val rawText = incoming.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString()
        incoming.removeExtra(Intent.EXTRA_TEXT)
        if (rawText.isNullOrBlank()) return

        pendingSharedText = truncateUtf16Safe(rawText, MAX_SHARED_TEXT_CHARS)
        if (notifyFlutter || methodChannel != null) {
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

    private fun extractStreamUris(intent: Intent): List<Uri> {
        val list = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java)
        } else {
            @Suppress("DEPRECATION")
            intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM)
        }
        return list?.filterNotNull() ?: emptyList()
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
        if (!isTrustedExternalContentUri(uri)) {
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
                val nowMs = System.currentTimeMillis()
                intakeDir.listFiles()
                    ?.sortedByDescending { it.lastModified() }
                    ?.drop(MAX_BATCH_FILES + 5)
                    ?.filter { nowMs - it.lastModified() > 120_000L }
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

    private fun resolveAndroidDeviceName(): String {
        val resolver = applicationContext.contentResolver
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N_MR1) {
            val globalName = runCatching {
                Settings.Global.getString(resolver, Settings.Global.DEVICE_NAME)
            }.getOrNull()
            sanitizeAndroidDeviceCandidate(globalName)?.let { return it }
        }

        val btName = runCatching {
            Settings.Secure.getString(resolver, "bluetooth_name")
        }.getOrNull()
        sanitizeAndroidDeviceCandidate(btName)?.let { return it }

        val manufacturer = (Build.MANUFACTURER ?: "").trim()
        val model = (Build.MODEL ?: "").trim()
        val combined = when {
            manufacturer.isEmpty() -> model
            model.isEmpty() -> manufacturer
            model.startsWith(manufacturer, ignoreCase = true) -> model
            else -> {
                val prettyMaker = manufacturer.replaceFirstChar { ch ->
                    if (ch.isLowerCase()) ch.titlecase() else ch.toString()
                }
                "$prettyMaker $model"
            }
        }
        return sanitizeAndroidDeviceCandidate(combined) ?: "Android 手机"
    }

    private fun sanitizeAndroidDeviceCandidate(raw: String?): String? {
        val trimmed = raw?.trim() ?: return null
        if (trimmed.isEmpty()) return null
        val lower = trimmed.lowercase()
        if (lower == "localhost" ||
            lower == "127.0.0.1" ||
            lower == "::1" ||
            lower == "unknown"
        ) {
            return null
        }
        return truncateUtf16Safe(trimmed, 64)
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
        pendingSharedFiles.clear()
        pendingShareRejectionReason = null
        methodChannel?.setMethodCallHandler(null)
        methodChannel = null
        pendingAutoStartResult = null
        pendingPickResult = null
        pendingExportResult = null
        pendingExportSourceFile = null
        releaseMulticast()
        intakeExecutor.shutdownNow()
        super.onDestroy()
    }
}
