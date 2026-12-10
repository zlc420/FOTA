package com.fota.fota_app

import android.content.ContentProvider
import android.content.ContentValues
import android.content.res.AssetFileDescriptor
import android.database.Cursor
import android.database.MatrixCursor
import android.net.Uri
import android.os.Bundle
import android.os.ParcelFileDescriptor
import android.provider.OpenableColumns
import android.webkit.MimeTypeMap
import java.io.File
import java.io.FileNotFoundException

/**
 * Pure-framework read-only ContentProvider serving staged clipboard files
 * exclusively from `cacheDir/clip_share/<uuid>/<name>`.
 */
class FotaClipProvider : ContentProvider() {
    companion object {
        const val CLIP_SHARE_DIR = "clip_share"
        private val DEFAULT_PROJECTION = arrayOf(
            OpenableColumns.DISPLAY_NAME,
            OpenableColumns.SIZE
        )
    }

    override fun onCreate(): Boolean = true

    private fun resolveAuthorizedFile(uri: Uri): File? {
        val ctx = context ?: return null
        val segments = uri.pathSegments ?: return null
        if (segments.size != 2) return null

        val uuid = segments[0]
        val name = segments[1]
        if (uuid.isEmpty() || name.isEmpty() ||
            uuid.contains('/') || uuid.contains('\\') || uuid == "." || uuid == ".." ||
            name.contains('/') || name.contains('\\') || name == "." || name == ".."
        ) {
            return null
        }

        return try {
            val baseDir = File(ctx.cacheDir, CLIP_SHARE_DIR).canonicalFile
            val basePrefix = baseDir.path + File.separator
            val uuidDir = File(baseDir, uuid).canonicalFile
            if (!uuidDir.path.startsWith(basePrefix) || uuidDir.parentFile?.path != baseDir.path) {
                return null
            }
            val target = File(uuidDir, name).canonicalFile
            if (!target.path.startsWith(basePrefix) ||
                target.parentFile?.path != uuidDir.path ||
                !target.exists() ||
                !target.isFile
            ) {
                return null
            }
            target
        } catch (_: Throwable) {
            null
        }
    }

    override fun openFile(uri: Uri, mode: String): ParcelFileDescriptor {
        if (mode != "r") {
            throw SecurityException("FotaClipProvider is read-only")
        }
        val file = resolveAuthorizedFile(uri)
            ?: throw FileNotFoundException("Unauthorized or missing clip file")
        return ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY)
    }

    override fun openTypedAssetFile(
        uri: Uri,
        mimeTypeFilter: String,
        opts: Bundle?
    ): AssetFileDescriptor? {
        if (mimeTypeFilter != "*/*") {
            throw FileNotFoundException("Only */* is supported by FotaClipProvider")
        }
        return super.openTypedAssetFile(uri, mimeTypeFilter, opts)
    }

    override fun getType(uri: Uri): String? {
        val file = resolveAuthorizedFile(uri) ?: return null
        val dot = file.name.lastIndexOf('.')
        if (dot >= 0 && dot < file.name.length - 1) {
            val ext = file.name.substring(dot + 1).lowercase()
            val mime = MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext)
            if (!mime.isNullOrBlank()) {
                return mime
            }
        }
        return "application/octet-stream"
    }

    override fun query(
        uri: Uri,
        projection: Array<out String>?,
        selection: String?,
        selectionArgs: Array<out String>?,
        sortOrder: String?
    ): Cursor? {
        val file = resolveAuthorizedFile(uri) ?: return null
        val cols = if (projection != null && projection.isNotEmpty()) projection else DEFAULT_PROJECTION
        val cursor = MatrixCursor(cols, 1)
        val row = arrayOfNulls<Any>(cols.size)
        for (i in cols.indices) {
            when (cols[i]) {
                OpenableColumns.DISPLAY_NAME -> row[i] = file.name
                OpenableColumns.SIZE -> row[i] = file.length()
                else -> row[i] = null
            }
        }
        cursor.addRow(row)
        return cursor
    }

    override fun insert(uri: Uri, values: ContentValues?): Uri? {
        throw UnsupportedOperationException("FotaClipProvider is read-only")
    }

    override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?): Int {
        throw UnsupportedOperationException("FotaClipProvider is read-only")
    }

    override fun update(
        uri: Uri,
        values: ContentValues?,
        selection: String?,
        selectionArgs: Array<out String>?
    ): Int {
        throw UnsupportedOperationException("FotaClipProvider is read-only")
    }
}
