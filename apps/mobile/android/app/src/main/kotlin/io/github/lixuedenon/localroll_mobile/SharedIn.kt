// apps/mobile/android/app/src/main/kotlin/io/github/lixuedenon/localroll_mobile/SharedIn.kt
package io.github.lixuedenon.localroll_mobile

import android.app.Activity
import android.content.ClipData
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.provider.OpenableColumns
import android.webkit.MimeTypeMap
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.File

/**
 * In the phone's "Share" menu (see lib/services/shared_in.dart). Shows
 * nothing itself: it hands what was shared to the one MainActivity (a second
 * one would mean a second app running) and closes.
 */
class ShareActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val uris = SharedIn.streams(this)
        val text = if (uris.isEmpty()) intent.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString() else null
        if (uris.isNotEmpty() || !text.isNullOrBlank()) {
            val go = Intent(this, MainActivity::class.java)
                .setAction(SharedIn.ACTION)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
            if (uris.isNotEmpty()) {
                // The right to read them goes along.
                val clip = ClipData.newRawUri("shared", uris.first())
                for (u in uris.drop(1)) clip.addItem(ClipData.Item(u))
                go.clipData = clip
                go.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            } else {
                go.putExtra(Intent.EXTRA_TEXT, text)
            }
            try {
                startActivity(go)
            } catch (e: Exception) {
                // Not ours to pass on, or far too many at once.
            }
        }
        finish()
    }
}

class SharedIn(private val activity: Activity) {
    companion object {
        const val ACTION = "io.github.lixuedenon.localroll_mobile.SHARED"
        private const val MOST = 500

        /** Files of other apps only ("content:"): never a path, never our own. */
        private fun good(ctx: Context, u: Uri?): Boolean =
            u != null && u.scheme == "content" && u.authority?.startsWith(ctx.packageName) != true

        /** What the other app shares, filtered. */
        fun streams(a: Activity): List<Uri> = extra(a.intent).filter { good(a, it) }.take(MOST)

        @Suppress("DEPRECATION")
        private fun extra(i: Intent): List<Uri> = try {
            if (i.action == Intent.ACTION_SEND_MULTIPLE) {
                i.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM)?.filterNotNull() ?: listOf()
            } else {
                listOfNotNull(i.getParcelableExtra<Uri>(Intent.EXTRA_STREAM))
            }
        } catch (e: Exception) {
            listOf()
        }
    }

    private var channel: MethodChannel? = null
    private var waiting: List<Uri> = listOf()
    private var text: String? = null
    private var has = false
    private var copying: List<Uri> = listOf()

    /** From onCreate / onNewIntent. */
    fun take(i: Intent?) {
        if (i == null || i.action != ACTION) return
        // Opened again from the list of recent apps: that was sent before.
        if (i.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0) return
        val c = i.clipData
        waiting = if (c == null) listOf() else (0 until c.itemCount).mapNotNull { c.getItemAt(it).uri }
            .filter { good(activity, it) }.take(MOST)
        text = i.getStringExtra(Intent.EXTRA_TEXT)
        has = waiting.isNotEmpty() || !text.isNullOrBlank()
        i.action = Intent.ACTION_MAIN // taken: not again when the screen turns
        if (has) channel?.invokeMethod("shared", null)
    }

    fun register(messenger: BinaryMessenger) {
        val ch = MethodChannel(messenger, "localroll/shared")
        channel = ch
        ch.setMethodCallHandler { call, result ->
            when (call.method) {
                "take" -> {
                    if (!has) {
                        result.success(null)
                    } else {
                        has = false
                        copying = waiting
                        result.success(mapOf("text" to text, "ids" to waiting.map { libraryId(it) }))
                        waiting = listOf()
                        text = null
                    }
                }
                "copy" -> {
                    val list = copying
                    copying = listOf()
                    Thread {
                        val paths = copy(list)
                        activity.runOnUiThread { result.success(paths) }
                    }.start()
                }
                else -> result.notImplemented()
            }
        }
    }

    /** A photo or video of the phone's library: its number; else empty. */
    private fun libraryId(u: Uri): String {
        if (u.authority != "media") return ""
        val s = u.pathSegments
        // external/images/media/123, external_primary/file/123
        if (s.size < 3 || !s[0].startsWith("external")) return ""
        return s.last().takeIf { it.isNotEmpty() && it.all(Char::isDigit) } ?: ""
    }

    /** The files into our own cache (yesterday's are thrown away). */
    private fun copy(list: List<Uri>): List<String> {
        val root = File(activity.cacheDir, "shared_in")
        val now = System.currentTimeMillis()
        root.listFiles()?.forEach { if (now - it.lastModified() > 24 * 60 * 60 * 1000L) it.deleteRecursively() }
        val out = ArrayList<String>()
        for ((n, u) in list.withIndex()) {
            try {
                // A folder each: two files may have the same name.
                val dir = File(root, "$now/$n")
                dir.mkdirs()
                val f = File(dir, nameOf(u, n))
                activity.contentResolver.openInputStream(u)?.use { i -> f.outputStream().use { o -> i.copyTo(o, 1 shl 20) } } ?: continue
                out.add(f.path)
            } catch (e: Exception) {
                // One that can't be read (or no room): the others still go.
            }
        }
        return out
    }

    /** Its name, as a plain file name (the other app chose it). */
    private fun nameOf(u: Uri, n: Int): String {
        var name: String? = null
        try {
            activity.contentResolver.query(u, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use {
                if (it.moveToFirst()) name = it.getString(0)
            }
        } catch (e: Exception) {
        }
        var clean = (name ?: "").map { if (it < ' ' || it in "/\\:*?\"<>|") '_' else it }.joinToString("").trim().trimStart('.')
        if (clean.isEmpty()) clean = "file-${n + 1}"
        if (!clean.contains('.')) {
            val ext = try {
                MimeTypeMap.getSingleton().getExtensionFromMimeType(activity.contentResolver.getType(u))
            } catch (e: Exception) { null }
            if (ext != null) clean += ".$ext"
        }
        return if (clean.length > 120) clean.takeLast(120) else clean
    }
}
