package com.example.electrowave_mobile

import android.app.Activity
import android.content.ClipData
import android.content.ContentResolver
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.provider.MediaStore
import android.system.Os
import java.io.File

/**
 * Receives audio files opened from other apps, which is also what makes the
 * system offer Electrowave as a default music app, and hands them to
 * [MainActivity].
 *
 * Not a filter on [MainActivity] itself: callers may start the activity inside
 * their own task, and a second MainActivity would take the shared Flutter
 * engine away from the first.
 */
class OpenAudioActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val uri = intent?.data
        if (intent?.action == Intent.ACTION_VIEW && uri != null) {
            val open = Intent(this, MainActivity::class.java)
                // Not as data: Flutter would navigate to it like to a link.
                .putExtra(OpenedAudio.EXTRA, uri.toString())
                .addFlags(
                    Intent.FLAG_ACTIVITY_NEW_TASK or
                        Intent.FLAG_ACTIVITY_CLEAR_TOP or
                        Intent.FLAG_ACTIVITY_SINGLE_TOP,
                )
            try {
                // Our access to the file ends with this activity: pass it on.
                // Grants cover data and clip data, but not extras.
                val granting = Intent(open)
                    .addFlags(intent.flags and Intent.FLAG_GRANT_READ_URI_PERMISSION)
                granting.clipData = ClipData.newRawUri(null, uri)
                startActivity(granting)
            } catch (_: SecurityException) {
                // Nothing was granted to pass on; the media permission may do.
                startActivity(open)
            }
        }
        // Theme.NoDisplay requires this before onResume.
        finish()
    }
}

object OpenedAudio {
    const val EXTRA = "electrowave_open"

    /**
     * The path behind [uri], or null when it is not a file on shared storage
     * (an attachment, a cloud file). The library works on paths, so a stream
     * alone is of no use to it. May block on the provider.
     */
    fun path(context: Context, uri: Uri): String? {
        val candidates = when (uri.scheme) {
            ContentResolver.SCHEME_FILE -> sequenceOf({ uri.path })
            ContentResolver.SCHEME_CONTENT ->
                sequenceOf({ dataColumn(context, uri) }, { descriptorPath(context, uri) })
            else -> return null
        }
        for (candidate in candidates) {
            try {
                val path = candidate()?.let(::sharedPath) ?: continue
                if (File(path).canRead()) return path
            } catch (_: Exception) {
                // Not every provider has the column or hands out plain files.
            }
        }
        return null
    }

    private fun dataColumn(context: Context, uri: Uri): String? {
        @Suppress("DEPRECATION")
        val column = MediaStore.MediaColumns.DATA
        return context.contentResolver.query(uri, arrayOf(column), null, null, null)?.use {
            if (it.moveToFirst()) it.getString(0) else null
        }
    }

    private fun descriptorPath(context: Context, uri: Uri): String? =
        context.contentResolver.openFileDescriptor(uri, "r")?.use {
            Os.readlink("/proc/self/fd/${it.fd}")
        }

    /**
     * [path] the way the folder scanner spells it, so an opened file is
     * recognised as the song already in the library. Null outside /storage.
     */
    private fun sharedPath(path: String): String? =
        File(path).canonicalPath
            .replaceFirst(Regex("^/data/media/(?=\\d+/)"), "/storage/emulated/")
            .replaceFirst(Regex("^/mnt/user/\\d+/"), "/storage/")
            .takeIf { it.startsWith("/storage/") }
}
