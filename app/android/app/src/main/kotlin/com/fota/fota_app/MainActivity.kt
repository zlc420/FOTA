package com.fota.fota_app

import android.Manifest
import android.app.Activity
import android.app.KeyguardManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.StatusBarManager
import android.content.ClipData
import android.content.ClipboardManager
import android.content.ComponentName
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.drawable.Icon
import android.net.Uri
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.os.PowerManager
import android.os.Process
import android.provider.DocumentsContract
import android.provider.MediaStore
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
        private const val MAX_FILE_BYTES = 64L * 1024L * 1024L * 1024L // 64 GiB (LAN)
        private const val MAX_BATCH_FILES = 20
        private const val MAX_CLIP_SHARE_ENTRIES = 10
        private const val TEMP_CACHE_MIN_AGE_MS = 120_000L
        private const val REQ_PICK_FILE = 49201
        private const val REQ_EXPORT_FILE = 49202
        private const val REQ_POST_NOTIFICATIONS = 49203
        private const val REQ_PICK_TREE = 49204
        private const val REQ_NOTIFICATION_PERMISSION = 49205
        private const val NOTIFICATION_CHANNEL_ID = "fota_transfer"
        const val EXTRA_QUICK_SEND_CLIPBOARD = "com.fota.fota_app.EXTRA_QUICK_SEND_CLIPBOARD"
        const val EXTRA_NOTIFICATION_ID = "com.fota.fota_app.EXTRA_NOTIFICATION_ID"
        private val TEMP_CACHE_SUBDIRS = arrayOf(
            "shared_intake",
            "picked_intake",
            "clip_intake",
            FotaClipProvider.CLIP_SHARE_DIR
        )
    }

    private val intakeExecutor = Executors.newSingleThreadExecutor()
    private var methodChannel: MethodChannel? = null
    private var multicastLock: WifiManager.MulticastLock? = null
    private var pendingSharedText: String? = null
    private val pendingSharedFiles = ArrayDeque<Map<String, Any>>()
    private var pendingShareRejectionReason: String? = null
    private var pendingQuickTileClipboard: Boolean = false
    private var pendingNotificationId: String? = null
    private var pendingAutoStartResult: MethodChannel.Result? = null
    private var pendingNotificationPermissionResult: MethodChannel.Result? = null
    private var pendingPickResult: MethodChannel.Result? = null
    private var pendingPickTreeResult: MethodChannel.Result? = null
    private var pendingExportResult: MethodChannel.Result? = null
    private var pendingExportSourceFile: File? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // Share intents are now auto-sent, so never replay one when the activity
        // is merely recreated (config/process restore) or relaunched from Recents.
        val launchedFromHistory =
            ((intent?.flags ?: 0) and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY) != 0
        if (savedInstanceState == null && !launchedFromHistory) {
            captureNotificationTapIntent(intent, notifyFlutter = false)
            captureQuickTileIntent(intent)
            captureSendIntent(intent, notifyFlutter = false)
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        captureNotificationTapIntent(intent, notifyFlutter = true)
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

    private fun captureNotificationTapIntent(incoming: Intent?, notifyFlutter: Boolean) {
        if (incoming == null) return
        val notificationId = incoming.getStringExtra(EXTRA_NOTIFICATION_ID)
        if (!notificationId.isNullOrBlank()) {
            incoming.removeExtra(EXTRA_NOTIFICATION_ID)
            val ch = methodChannel
            if (notifyFlutter && ch != null) {
                ch.invokeMethod(
                    "onNotificationTapped",
                    mapOf("id" to notificationId)
                )
            } else {
                pendingNotificationId = notificationId
            }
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
        ch.invokeMethod(
            "onQuickTileClipboardSend",
            null,
            object : MethodChannel.Result {
                override fun success(result: Any?) {
                    pendingQuickTileClipboard = false
                }

                override fun error(
                    errorCode: String,
                    errorMessage: String?,
                    errorDetails: Any?
                ) {
                    // Keep pendingQuickTileClipboard so pollQuickTileClipboard() can recover.
                }

                override fun notImplemented() {
                    // Dart MethodCallHandler not registered yet on cold start; keep for pollQuickTileClipboard().
                }
            }
        )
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
                "isUserScreenIdle" -> {
                    result.success(isUserScreenIdle())
                }
                "isMainWindowVisible" -> {
                    result.success(true)
                }
                "showTransferNotification" -> {
                    val id = call.argument<String>("id")
                    val title = call.argument<String>("title") ?: ""
                    val body = call.argument<String>("body") ?: ""
                    if (id.isNullOrBlank()) {
                        result.success(false)
                    } else {
                        result.success(showTransferNotification(id, title, body))
                    }
                }
                "consumeNotificationTap" -> {
                    val id = pendingNotificationId
                    pendingNotificationId = null
                    result.success(id)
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
                        val kind = runCatching { call.argument<String>("kind") }.getOrNull() ?: "any"
                        pendingPickResult = result
                        val pickIntent = buildPickFileIntent(kind)
                        try {
                            @Suppress("DEPRECATION")
                            startActivityForResult(pickIntent, REQ_PICK_FILE)
                        } catch (t: Throwable) {
                            pendingPickResult = null
                            result.error("UNAVAILABLE", t.message, null)
                        }
                    }
                }
                "pickReceiveDirectory" -> {
                    if (pendingPickTreeResult != null) {
                        result.error("BUSY", "Directory picker is already active", null)
                    } else {
                        pendingPickTreeResult = result
                        val treeIntent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
                            addFlags(
                                Intent.FLAG_GRANT_READ_URI_PERMISSION or
                                    Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                                    Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION or
                                    Intent.FLAG_GRANT_PREFIX_URI_PERMISSION
                            )
                        }
                        try {
                            @Suppress("DEPRECATION")
                            startActivityForResult(treeIntent, REQ_PICK_TREE)
                        } catch (_: Throwable) {
                            pendingPickTreeResult = null
                            result.success(null)
                        }
                    }
                }
                "describeReceiveDirectory" -> {
                    val custom = runCatching { call.argument<String>("custom") }.getOrNull() ?: ""
                    result.success(describeReceiveDirectory(custom))
                }
                "mirrorToCustomDirectory" -> {
                    val sourcePath = call.argument<String>("sourcePath")
                    val fileName = call.argument<String>("fileName")
                    val mimeType = call.argument<String>("mimeType") ?: "application/octet-stream"
                    val treeUri = call.argument<String>("treeUri")
                    if (sourcePath.isNullOrBlank() || fileName.isNullOrBlank() || treeUri.isNullOrBlank()) {
                        result.success(null)
                        return@setMethodCallHandler
                    }
                    intakeExecutor.execute {
                        val mirrored = mirrorToCustomDirectorySafely(
                            sourcePath = sourcePath,
                            fileName = fileName,
                            mimeType = mimeType,
                            treeUriStr = treeUri
                        )
                        runOnUiThread {
                            result.success(mirrored)
                        }
                    }
                }
                "publishToPublicDirectory" -> {
                    val sourcePath = call.argument<String>("sourcePath")
                    val fileName = call.argument<String>("fileName")
                    val mimeType = call.argument<String>("mimeType") ?: "application/octet-stream"
                    if (sourcePath.isNullOrBlank() || fileName.isNullOrBlank()) {
                        result.success(null)
                        return@setMethodCallHandler
                    }
                    intakeExecutor.execute {
                        val published = publishToPublicDirectorySafely(
                            sourcePath = sourcePath,
                            fileName = fileName,
                            mimeType = mimeType
                        )
                        runOnUiThread {
                            result.success(published)
                        }
                    }
                }
                "getNativeTempCacheBytes" -> {
                    intakeExecutor.execute {
                        val bytes = computeNativeTempCacheBytes()
                        runOnUiThread {
                            result.success(bytes)
                        }
                    }
                }
                "clearNativeTempCache" -> {
                    val protectedPaths = call.argument<List<*>>("protectedPaths")
                        ?.filterIsInstance<String>()
                        ?: emptyList()
                    intakeExecutor.execute {
                        val freed = clearNativeTempCache(protectedPaths)
                        runOnUiThread {
                            result.success(freed)
                        }
                    }
                }
                "writeFileToClipboard" -> {
                    val path = call.argument<String>("path")
                    if (path.isNullOrBlank()) {
                        result.success(false)
                        return@setMethodCallHandler
                    }
                    intakeExecutor.execute {
                        val staged = stageFileForClipboardShare(path)
                        runOnUiThread {
                            if (staged == null || isDestroyed) {
                                result.success(false)
                                return@runOnUiThread
                            }
                            val ok = setClipboardUri(staged.first, staged.second)
                            result.success(ok)
                        }
                    }
                }
                "readClipboardPayload" -> {
                    val materializeFile = call.argument<Boolean>("materializeFile") ?: true
                    handleReadClipboardPayload(materializeFile, result)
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
                                Icon.createWithResource(this, R.drawable.ic_stat_fota),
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
                "configureBackgroundKeepAlive" -> {
                    val enabled = call.argument<Boolean>("enabled") ?: false
                    val ok = if (enabled) {
                        FotaKeepAliveService.start(this)
                    } else {
                        FotaKeepAliveService.stop(this)
                    }
                    result.success(ok)
                }
                "isBatteryOptimizationIgnored" -> {
                    result.success(isBatteryOptimizationIgnored())
                }
                "requestIgnoreBatteryOptimization" -> {
                    result.success(requestIgnoreBatteryOptimization())
                }
                "hasNotificationPermission" -> {
                    result.success(hasNotificationPermission())
                }
                "requestNotificationPermission" -> {
                    handleRequestNotificationPermission(result)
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

    private fun isBatteryOptimizationIgnored(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) {
            return true
        }
        return try {
            val powerManager =
                applicationContext.getSystemService(Context.POWER_SERVICE) as? PowerManager
            powerManager?.isIgnoringBatteryOptimizations(packageName) ?: false
        } catch (_: Throwable) {
            false
        }
    }

    private fun requestIgnoreBatteryOptimization(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) {
            return true
        }
        try {
            val directIntent = Intent(
                Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                Uri.parse("package:$packageName")
            )
            startActivity(directIntent)
            return true
        } catch (_: Throwable) {
            // Fall back to the general battery optimization settings screen on OEM ROMs
            // that disallow or omit the direct package request dialog.
        }
        return try {
            val fallbackIntent = Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS)
            startActivity(fallbackIntent)
            true
        } catch (_: Throwable) {
            false
        }
    }

    private fun hasNotificationPermission(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
            return true
        }
        return checkSelfPermission(
            Manifest.permission.POST_NOTIFICATIONS
        ) == PackageManager.PERMISSION_GRANTED
    }

    private fun handleRequestNotificationPermission(result: MethodChannel.Result) {
        if (hasNotificationPermission()) {
            result.success(true)
            return
        }
        pendingNotificationPermissionResult?.let { prev ->
            pendingNotificationPermissionResult = null
            prev.success(false)
        }
        pendingNotificationPermissionResult = result
        try {
            requestPermissions(
                arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                REQ_NOTIFICATION_PERMISSION
            )
        } catch (_: Throwable) {
            pendingNotificationPermissionResult = null
            result.success(false)
        }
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
        } else if (requestCode == REQ_NOTIFICATION_PERMISSION) {
            val callback = pendingNotificationPermissionResult
            pendingNotificationPermissionResult = null
            val granted = grantResults.isNotEmpty() &&
                grantResults[0] == PackageManager.PERMISSION_GRANTED
            callback?.success(granted)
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

        if (requestCode == REQ_PICK_TREE) {
            val callback = pendingPickTreeResult
            pendingPickTreeResult = null
            if (callback == null) return

            val uri = if (resultCode == Activity.RESULT_OK) data?.data else null
            if (uri == null) {
                callback.success(null)
                return
            }

            val resolver = applicationContext.contentResolver
            val rwFlags = Intent.FLAG_GRANT_READ_URI_PERMISSION or
                Intent.FLAG_GRANT_WRITE_URI_PERMISSION
            try {
                resolver.takePersistableUriPermission(uri, rwFlags)
            } catch (_: SecurityException) {
                // Persistable permission may not be granted by some providers or quota reached.
            } catch (_: Throwable) {
                // Ignore unexpected provider errors.
            }

            val persisted = runCatching { resolver.persistedUriPermissions }.getOrNull().orEmpty()
            val hasCurrentRw = persisted.any { perm ->
                perm.uri == uri && perm.isReadPermission && perm.isWritePermission
            }
            if (!hasCurrentRw) {
                callback.success(null)
                return
            }

            for (perm in persisted) {
                if (perm.uri != uri) {
                    val releaseFlags =
                        (if (perm.isReadPermission) Intent.FLAG_GRANT_READ_URI_PERMISSION else 0) or
                            (if (perm.isWritePermission) Intent.FLAG_GRANT_WRITE_URI_PERMISSION else 0)
                    if (releaseFlags != 0) {
                        try {
                            resolver.releasePersistableUriPermission(perm.uri, releaseFlags)
                        } catch (_: SecurityException) {
                            // Ignore if already revoked.
                        } catch (_: Throwable) {
                            // Ignore unexpected provider errors.
                        }
                    }
                }
            }
            callback.success(uri.toString())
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
                                append("${rejectedCount} 个文件超过单文件上限或无法读取")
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

    private fun isUserScreenIdle(): Boolean {
        return try {
            val powerManager = applicationContext.getSystemService(Context.POWER_SERVICE) as? PowerManager
            val keyguardManager = applicationContext.getSystemService(Context.KEYGUARD_SERVICE) as? KeyguardManager
            val notInteractive = powerManager != null && !powerManager.isInteractive
            val locked = keyguardManager != null && keyguardManager.isKeyguardLocked
            notInteractive || locked
        } catch (_: Throwable) {
            false
        }
    }

    private fun showTransferNotification(id: String, title: String, body: String): Boolean {
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                val granted = checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) ==
                    PackageManager.PERMISSION_GRANTED
                if (!granted) {
                    return false
                }
            }
            val nm = applicationContext.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
                ?: return false
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val channel = NotificationChannel(
                    NOTIFICATION_CHANNEL_ID,
                    "FOTA 传输通知",
                    NotificationManager.IMPORTANCE_DEFAULT
                )
                nm.createNotificationChannel(channel)
            }
            val clickIntent = Intent(applicationContext, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
                putExtra(EXTRA_NOTIFICATION_ID, id)
            }
            val piFlags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
            } else {
                PendingIntent.FLAG_UPDATE_CURRENT
            }
            val pendingIntent = PendingIntent.getActivity(
                applicationContext,
                id.hashCode(),
                clickIntent,
                piFlags
            )
            val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Notification.Builder(applicationContext, NOTIFICATION_CHANNEL_ID)
            } else {
                @Suppress("DEPRECATION")
                Notification.Builder(applicationContext)
            }
            val notification = builder
                .setSmallIcon(R.drawable.ic_stat_fota)
                .setContentTitle(title)
                .setContentText(body)
                .setContentIntent(pendingIntent)
                .setAutoCancel(true)
                .build()
            nm.notify(id.hashCode(), notification)
            true
        } catch (_: Throwable) {
            false
        }
    }

    private fun buildPickFileIntent(kind: String): Intent {
        if (kind == "image") {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                val photoIntent = Intent(MediaStore.ACTION_PICK_IMAGES).apply {
                    type = "image/*"
                }
                if (photoIntent.resolveActivity(packageManager) != null) {
                    return photoIntent
                }
            }
            return Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                addCategory(Intent.CATEGORY_OPENABLE)
                type = "image/*"
            }
        }
        return Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "*/*"
        }
    }

    private fun defaultReceiveDirPath(): String {
        return File(applicationContext.noBackupFilesDir, "received_files").absolutePath
    }

    private fun describeReceiveDirectory(custom: String): String {
        val trimmed = custom.trim()
        if (trimmed.isEmpty()) {
            return defaultReceiveDirPath()
        }
        if (!trimmed.startsWith("content://", ignoreCase = true)) {
            return trimmed
        }
        return try {
            val uri = Uri.parse(trimmed)
            val docId = DocumentsContract.getTreeDocumentId(uri)
            if (docId.isNullOrBlank()) {
                return defaultReceiveDirPath()
            }
            val colonIdx = docId.indexOf(':')
            if (colonIdx < 0) {
                return docId
            }
            val volume = docId.substring(0, colonIdx)
            val relPath = docId.substring(colonIdx + 1).trimStart('/')
            if (volume.equals("primary", ignoreCase = true)) {
                if (relPath.isEmpty()) "内部存储" else "内部存储/$relPath"
            } else if (volume.isNotEmpty()) {
                if (relPath.isEmpty()) volume else "$volume/$relPath"
            } else {
                defaultReceiveDirPath()
            }
        } catch (_: Throwable) {
            defaultReceiveDirPath()
        }
    }

    private fun mirrorToCustomDirectorySafely(
        sourcePath: String,
        fileName: String,
        mimeType: String,
        treeUriStr: String
    ): String? {
        val sourceFile = validateReceivedFileForExport(sourcePath) ?: return null
        val treeUri = runCatching { Uri.parse(treeUriStr) }.getOrNull() ?: return null
        if (!isTrustedExternalContentUri(treeUri)) {
            return null
        }
        val resolver = applicationContext.contentResolver
        var createdUri: Uri? = null
        return try {
            val treeDocId = DocumentsContract.getTreeDocumentId(treeUri)
            if (treeDocId.isNullOrBlank()) {
                return null
            }
            val parentDocUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, treeDocId)
            val effectiveMime = mimeType.ifBlank { "application/octet-stream" }
            val safeName = sanitizeClipFileName(fileName)
            createdUri = DocumentsContract.createDocument(
                resolver,
                parentDocUri,
                effectiveMime,
                safeName
            ) ?: return null
            val outStream = resolver.openOutputStream(createdUri, "w") ?: run {
                runCatching { DocumentsContract.deleteDocument(resolver, createdUri) }
                return null
            }
            outStream.use { out ->
                FileInputStream(sourceFile).use { input ->
                    val buf = ByteArray(64 * 1024)
                    while (true) {
                        val n = input.read(buf)
                        if (n <= 0) break
                        out.write(buf, 0, n)
                    }
                    out.flush()
                }
            }
            createdUri.toString()
        } catch (_: Throwable) {
            if (createdUri != null) {
                runCatching { DocumentsContract.deleteDocument(resolver, createdUri) }
            }
            null
        }
    }

    /**
     * Publishes a received file into Android's public MediaStore folder
     * (`Pictures/FOTA`, `Movies/FOTA`, or `Download/FOTA`) on API 29+ without
     * requiring any storage runtime permission or per-file save dialog.
     */
    private fun publishToPublicDirectorySafely(
        sourcePath: String,
        fileName: String,
        mimeType: String
    ): String? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
            return null
        }
        val sourceFile = validateReceivedFileForExport(sourcePath) ?: return null
        val safeName = sanitizeClipFileName(fileName)
        val effectiveMime = mimeType.ifBlank { "application/octet-stream" }
        val lowerMime = effectiveMime.lowercase()

        val targets = when {
            lowerMime.startsWith("image/") -> listOf(
                Triple(
                    MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
                    "${Environment.DIRECTORY_PICTURES}/FOTA",
                    "Pictures/FOTA"
                ),
                Triple(
                    MediaStore.Downloads.EXTERNAL_CONTENT_URI,
                    "${Environment.DIRECTORY_DOWNLOADS}/FOTA",
                    "Download/FOTA"
                )
            )
            lowerMime.startsWith("video/") -> listOf(
                Triple(
                    MediaStore.Video.Media.EXTERNAL_CONTENT_URI,
                    "${Environment.DIRECTORY_MOVIES}/FOTA",
                    "Movies/FOTA"
                ),
                Triple(
                    MediaStore.Downloads.EXTERNAL_CONTENT_URI,
                    "${Environment.DIRECTORY_DOWNLOADS}/FOTA",
                    "Download/FOTA"
                )
            )
            else -> listOf(
                Triple(
                    MediaStore.Downloads.EXTERNAL_CONTENT_URI,
                    "${Environment.DIRECTORY_DOWNLOADS}/FOTA",
                    "Download/FOTA"
                )
            )
        }

        val resolver = applicationContext.contentResolver
        for ((collectionUri, relPath, displayDir) in targets) {
            val values = ContentValues().apply {
                put(MediaStore.MediaColumns.DISPLAY_NAME, safeName)
                put(MediaStore.MediaColumns.MIME_TYPE, effectiveMime)
                put(MediaStore.MediaColumns.RELATIVE_PATH, relPath)
                put(MediaStore.MediaColumns.IS_PENDING, 1)
            }
            var insertedUri: Uri? = null
            try {
                insertedUri = resolver.insert(collectionUri, values) ?: continue
                val outStream = resolver.openOutputStream(insertedUri, "w") ?: run {
                    runCatching { resolver.delete(insertedUri, null, null) }
                    continue
                }
                outStream.use { out ->
                    FileInputStream(sourceFile).use { input ->
                        val buf = ByteArray(64 * 1024)
                        while (true) {
                            val n = input.read(buf)
                            if (n <= 0) break
                            out.write(buf, 0, n)
                        }
                        out.flush()
                    }
                }
                val finalizeValues = ContentValues().apply {
                    put(MediaStore.MediaColumns.IS_PENDING, 0)
                }
                resolver.update(insertedUri, finalizeValues, null, null)
                return "$displayDir/$safeName"
            } catch (_: Throwable) {
                if (insertedUri != null) {
                    runCatching { resolver.delete(insertedUri, null, null) }
                }
            }
        }
        return null
    }

    private fun computeNativeTempCacheBytes(): Long {
        var total = 0L
        for (subdir in TEMP_CACHE_SUBDIRS) {
            val dir = File(applicationContext.cacheDir, subdir)
            if (!dir.exists() || !dir.isDirectory) continue
            val rootCanonical = runCatching { dir.canonicalFile }.getOrNull() ?: continue
            total += computeDirSizeSafely(rootCanonical, rootCanonical, depth = 0)
        }
        return total
    }

    private fun clearNativeTempCache(protectedPaths: List<String> = emptyList()): Long {
        var freed = 0L
        val cutoffMs = System.currentTimeMillis() - TEMP_CACHE_MIN_AGE_MS
        val protectedCanonicalPaths = HashSet<String>(protectedPaths.size)
        for (raw in protectedPaths) {
            if (raw.isBlank()) continue
            runCatching { File(raw).canonicalFile.path }
                .getOrNull()
                ?.let { protectedCanonicalPaths.add(it) }
        }
        for (subdir in TEMP_CACHE_SUBDIRS) {
            val dir = File(applicationContext.cacheDir, subdir)
            if (!dir.exists() || !dir.isDirectory) continue
            val rootCanonical = runCatching { dir.canonicalFile }.getOrNull() ?: continue
            val preservePath = if (subdir == FotaClipProvider.CLIP_SHARE_DIR) {
                runCatching {
                    rootCanonical.listFiles()
                        ?.filter { it.isDirectory }
                        ?.maxByOrNull { it.lastModified() }
                        ?.canonicalFile
                        ?.path
                }.getOrNull()
            } else {
                null
            }
            freed += clearDirContentsSafely(
                baseRoot = rootCanonical,
                current = rootCanonical,
                removeSelf = false,
                depth = 0,
                cutoffMs = cutoffMs,
                preservePath = preservePath,
                protectedPaths = protectedCanonicalPaths
            )
        }
        return freed
    }

    private fun computeDirSizeSafely(baseRoot: File, current: File, depth: Int): Long {
        if (depth > 8) return 0L
        val basePrefix = baseRoot.path + File.separator
        var sum = 0L
        val children = runCatching { current.listFiles() }.getOrNull() ?: return 0L
        for (child in children) {
            val canonical = runCatching { child.canonicalFile }.getOrNull() ?: continue
            if (!canonical.path.startsWith(basePrefix)) continue
            if (canonical.isDirectory) {
                sum += computeDirSizeSafely(baseRoot, canonical, depth + 1)
            } else if (canonical.isFile) {
                sum += canonical.length()
            }
        }
        return sum
    }

    private fun clearDirContentsSafely(
        baseRoot: File,
        current: File,
        removeSelf: Boolean,
        depth: Int,
        cutoffMs: Long = Long.MAX_VALUE,
        preservePath: String? = null,
        protectedPaths: Set<String> = emptySet()
    ): Long {
        if (depth > 8) return 0L
        val basePrefix = baseRoot.path + File.separator
        var freed = 0L
        val children = runCatching { current.listFiles() }.getOrNull() ?: emptyArray()
        for (child in children) {
            val canonical = runCatching { child.canonicalFile }.getOrNull() ?: continue
            if (!canonical.path.startsWith(basePrefix)) continue
            if (preservePath != null && canonical.path == preservePath) continue
            if (protectedPaths.contains(canonical.path)) continue
            if (canonical.isDirectory) {
                freed += clearDirContentsSafely(
                    baseRoot = baseRoot,
                    current = canonical,
                    removeSelf = true,
                    depth = depth + 1,
                    cutoffMs = cutoffMs,
                    preservePath = preservePath,
                    protectedPaths = protectedPaths
                )
            } else if (canonical.isFile) {
                if (canonical.lastModified() > cutoffMs) continue
                val len = canonical.length()
                if (runCatching { canonical.delete() }.getOrDefault(false)) {
                    freed += len
                }
            }
        }
        if (removeSelf && current.lastModified() <= cutoffMs) {
            runCatching { current.delete() }
        }
        return freed
    }

    private fun sanitizeClipFileName(raw: String): String {
        val base = raw.substringAfterLast('/').substringAfterLast('\\').trim()
        val cleaned = buildString(base.length) {
            for (ch in base) {
                if (ch.code >= 0x20 && ch != '/' && ch != '\\' && ch != '\u0000') {
                    append(ch)
                }
            }
        }.trim()
        if (cleaned.isEmpty() || cleaned == "." || cleaned == "..") {
            return "shared_file"
        }
        return truncateUtf16Safe(cleaned, 128)
    }

    private fun stageFileForClipboardShare(rawPath: String): Pair<String, String>? {
        val source = validateReceivedFileForExport(rawPath) ?: return null
        return try {
            if (source.length() > MAX_FILE_BYTES) {
                return null
            }
            val clipShareRoot = File(applicationContext.cacheDir, FotaClipProvider.CLIP_SHARE_DIR)
            if (!clipShareRoot.exists()) {
                clipShareRoot.mkdirs()
            }
            // Keep cache bounded by pruning oldest staged clip directories.
            val existing = clipShareRoot.listFiles()
                ?.filter { it.isDirectory }
                ?.sortedByDescending { it.lastModified() }
                .orEmpty()
            if (existing.size >= MAX_CLIP_SHARE_ENTRIES) {
                val rootCanonical = clipShareRoot.canonicalFile
                existing.drop(MAX_CLIP_SHARE_ENTRIES - 1).forEach { oldDir ->
                    val oldCanonical = runCatching { oldDir.canonicalFile }.getOrNull()
                    if (oldCanonical != null && oldCanonical.path.startsWith(rootCanonical.path + File.separator)) {
                        clearDirContentsSafely(rootCanonical, oldCanonical, removeSelf = true, depth = 0)
                    }
                }
            }

            val uuid = UUID.randomUUID().toString()
            val safeName = sanitizeClipFileName(source.name)
            val entryDir = File(clipShareRoot, uuid)
            if (!entryDir.mkdirs() && !entryDir.isDirectory) {
                return null
            }
            val destFile = File(entryDir, safeName)
            FileInputStream(source).use { input ->
                FileOutputStream(destFile).use { output ->
                    val buf = ByteArray(64 * 1024)
                    while (true) {
                        val n = input.read(buf)
                        if (n <= 0) break
                        output.write(buf, 0, n)
                    }
                    output.fd.sync()
                }
            }
            Pair(uuid, safeName)
        } catch (_: Throwable) {
            null
        }
    }

    private fun setClipboardUri(uuid: String, safeName: String): Boolean {
        return try {
            val uri = Uri.Builder()
                .scheme("content")
                .authority("$packageName.clip")
                .appendPath(uuid)
                .appendPath(safeName)
                .build()
            val cm = applicationContext.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                ?: return false
            val clip = ClipData.newUri(applicationContext.contentResolver, safeName, uri)
            cm.setPrimaryClip(clip)
            true
        } catch (_: Throwable) {
            false
        }
    }

    private fun handleReadClipboardPayload(
        materializeFile: Boolean,
        result: MethodChannel.Result
    ) {
        try {
            val cm = applicationContext.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
            val clip = cm?.primaryClip
            if (clip == null || clip.itemCount <= 0) {
                result.success(null)
                return
            }
            val item = clip.getItemAt(0)
            val uri = item.uri
            if (uri != null && "content".equals(uri.scheme, ignoreCase = true)) {
                val authority = uri.authority?.substringAfterLast('@') ?: ""
                if (authority.equals("$packageName.clip", ignoreCase = true)) {
                    // Signal our own clipboard URI so Dart skips sync without falling back to Clipboard.getData.
                    result.success(mapOf("type" to "self"))
                    return
                }
                if (!materializeFile) {
                    result.success(null)
                    return
                }
                if (isTrustedExternalContentUri(uri)) {
                    intakeExecutor.execute {
                        val copied = copyExternalContentUriSafely(uri, "clip_intake")
                        val payload = if (copied != null) {
                            HashMap<String, Any>(copied).apply {
                                put("type", "file")
                            }
                        } else {
                            null
                        }
                        runOnUiThread {
                            result.success(payload)
                        }
                    }
                    return
                }
                result.success(null)
                return
            }

            val text = item.coerceToText(applicationContext)?.toString()
            if (!text.isNullOrEmpty()) {
                result.success(
                    mapOf(
                        "type" to "text",
                        "text" to truncateUtf16Safe(text, MAX_SHARED_TEXT_CHARS)
                    )
                )
            } else {
                result.success(null)
            }
        } catch (_: Throwable) {
            result.success(null)
        }
    }

    override fun onDestroy() {
        pendingSharedFiles.clear()
        pendingShareRejectionReason = null
        pendingNotificationId = null
        methodChannel?.setMethodCallHandler(null)
        methodChannel = null
        pendingAutoStartResult = null
        pendingPickResult = null
        pendingPickTreeResult = null
        pendingExportResult = null
        pendingExportSourceFile = null
        releaseMulticast()
        intakeExecutor.shutdownNow()
        super.onDestroy()
    }
}
