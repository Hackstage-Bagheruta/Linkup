package org.linkup.app.ble

import android.content.ClipData
import android.content.ContentProvider
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.database.Cursor
import android.database.MatrixCursor
import android.net.Uri
import android.os.ParcelFileDescriptor
import android.provider.OpenableColumns
import java.io.File
import java.io.FileNotFoundException

/**
 * Read-only FileProvider ContentProvider exposing app-private LOG-v1 JSONL file
 * (files/logs/linkup-log-v1.jsonl) for offline ACTION_SEND sharing (Nearby/Quick Share/USB/BT).
 * Zero AndroidX dependency, strict single-file allowlist (no path traversal).
 */
class LinkUpLogFileProvider : ContentProvider() {

    override fun onCreate(): Boolean = true

    override fun getType(uri: Uri): String? =
        if (isAllowedLogUri(uri)) MIME_TEXT_PLAIN else null

    override fun query(
        uri: Uri,
        projection: Array<out String>?,
        selection: String?,
        selectionArgs: Array<out String>?,
        sortOrder: String?,
    ): Cursor? {
        if (!isAllowedLogUri(uri)) return null
        val file = resolveLogFile(context ?: return null)
        val cols = projection ?: arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE)
        val cursor = MatrixCursor(cols, 1)
        val row = Array<Any?>(cols.size) { idx ->
            when (cols[idx]) {
                OpenableColumns.DISPLAY_NAME -> uri.getQueryParameter("name") ?: LOG_FILE_NAME
                OpenableColumns.SIZE -> if (file.exists()) file.length() else 0L
                else -> null
            }
        }
        cursor.addRow(row)
        return cursor
    }

    override fun openFile(uri: Uri, mode: String): ParcelFileDescriptor {
        if (!isAllowedLogUri(uri)) {
            throw FileNotFoundException("Disallowed URI: $uri")
        }
        if (mode != "r") {
            throw SecurityException("Read-only log provider; rejected mode=$mode")
        }
        val ctx = context ?: throw FileNotFoundException("No context")
        val file = resolveLogFile(ctx)
        file.parentFile?.mkdirs()
        if (!file.exists()) {
            file.createNewFile()
        }
        return ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY)
    }

    override fun insert(uri: Uri, values: ContentValues?): Uri? =
        throw UnsupportedOperationException("Read-only log provider")

    override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?): Int =
        throw UnsupportedOperationException("Read-only log provider")

    override fun update(
        uri: Uri,
        values: ContentValues?,
        selection: String?,
        selectionArgs: Array<out String>?,
    ): Int = throw UnsupportedOperationException("Read-only log provider")

    private fun isAllowedLogUri(uri: Uri): Boolean =
        uri.path == "/$LOG_SUBDIR/$LOG_FILE_NAME"

    companion object {
        const val AUTHORITY = "org.linkup.app.fileprovider"
        const val LOG_SUBDIR = "logs"
        const val LOG_FILE_NAME = "linkup-log-v1.jsonl"
        const val MIME_TEXT_PLAIN = "text/plain"

        fun resolveLogFile(context: Context): File =
            File(File(context.filesDir, LOG_SUBDIR), LOG_FILE_NAME)

        fun buildShareUri(ownShortHex: String): Uri =
            Uri.Builder()
                .scheme("content")
                .authority(AUTHORITY)
                .appendPath(LOG_SUBDIR)
                .appendPath(LOG_FILE_NAME)
                .appendQueryParameter("name", "linkup-android-$ownShortHex.jsonl")
                .build()

        fun buildExportIntent(context: Context, ownShortHex: String): Intent {
            val file = resolveLogFile(context)
            file.parentFile?.mkdirs()
            if (!file.exists()) file.createNewFile()
            val uri = buildShareUri(ownShortHex)
            val sendIntent = Intent(Intent.ACTION_SEND).apply {
                type = MIME_TEXT_PLAIN
                putExtra(Intent.EXTRA_STREAM, uri)
                putExtra(Intent.EXTRA_SUBJECT, "LinkUp Android LOG-v1 ($ownShortHex)")
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                clipData = ClipData.newRawUri("LinkUp LOG-v1", uri)
            }
            return Intent.createChooser(sendIntent, "Export LinkUp LOG-v1 (Offline)")
        }
    }
}
