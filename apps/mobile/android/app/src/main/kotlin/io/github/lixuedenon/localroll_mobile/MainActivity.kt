// apps/mobile/android/app/src/main/kotlin/io/github/lixuedenon/localroll_mobile/MainActivity.kt
package io.github.lixuedenon.localroll_mobile

import android.Manifest
import android.content.Intent
import android.net.Uri
import android.graphics.Bitmap
import android.graphics.Color
import android.graphics.pdf.PdfRenderer
import android.os.ParcelFileDescriptor
import java.io.ByteArrayOutputStream
import java.io.File
import android.content.pm.PackageManager
import android.os.BatteryManager
import android.os.Build
import android.provider.MediaStore
import android.os.StatFs
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

// A FragmentActivity: the face / fingerprint prompt (local_auth) needs one.
class MainActivity : FlutterFragmentActivity() {
    // Made with the activity: it registers for an answer of the lock screen.
    private val ownerKey = OwnerKey(this)
    private val sharedIn = SharedIn(this)
    private val extras = PhoneExtras(this)

    override fun onCreate(savedInstanceState: android.os.Bundle?) {
        super.onCreate(savedInstanceState)
        if (savedInstanceState == null) sharedIn.take(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        sharedIn.take(intent)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        ownerKey.register(flutterEngine.dartExecutor.binaryMessenger)
        sharedIn.register(flutterEngine.dartExecutor.binaryMessenger)
        extras.register(flutterEngine.dartExecutor.binaryMessenger)
        Notify.register(this, flutterEngine.dartExecutor.binaryMessenger)
        // The direct connection's library (see lib/services/direct_link.dart).
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "localroll/direct")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    // Its licences: with them the library is in this app.
                    "licences" -> result.success(
                        try {
                            assets.open("keepnear_p2p_licences.txt").bufferedReader().use { it.readText() }
                        } catch (e: Exception) { null }
                    )
                    "load" -> try {
                        System.loadLibrary("keepnear_p2p")
                        result.success(io.github.lixuedenon.keepnear.Direct.init(applicationContext))
                    } catch (e: Throwable) {
                        result.error("load", e.toString(), null)
                    }
                    else -> result.notImplemented()
                }
            }
        // Opening files (see lib/ui/open_file.dart): Android has no system
        // preview, so only web addresses are handled here.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "localroll/files")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    // The phone's own name from its settings ("Device name"),
                    // else maker and model.
                    "deviceName" -> {
                        val set = try {
                            android.provider.Settings.Global.getString(contentResolver, "device_name")
                        } catch (e: Exception) { null }
                        val model = if (Build.MODEL.startsWith(Build.MANUFACTURER, ignoreCase = true)) Build.MODEL
                            else "${Build.MANUFACTURER.replaceFirstChar { it.uppercase() }} ${Build.MODEL}"
                        result.success(if (set.isNullOrBlank()) model else set)
                    }
                    "preview" -> result.success(false)
                    "clipboardImage" -> {
                        // A picture on the clipboard (copied image) as JPEG; null: none.
                        val cm = getSystemService(android.content.Context.CLIPBOARD_SERVICE) as android.content.ClipboardManager
                        val uri = cm.primaryClip?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.uri
                        val type = uri?.let { try { contentResolver.getType(it) } catch (e: Exception) { null } }
                        if (uri == null || type == null || !type.startsWith("image/")) {
                            result.success(null)
                        } else {
                            Thread {
                                try {
                                    val bmp = contentResolver.openInputStream(uri)?.use { android.graphics.BitmapFactory.decodeStream(it) }
                                    if (bmp == null) {
                                        runOnUiThread { result.success(null) }
                                    } else {
                                        val out = ByteArrayOutputStream()
                                        bmp.compress(Bitmap.CompressFormat.JPEG, 92, out)
                                        bmp.recycle()
                                        val bytes = out.toByteArray()
                                        runOnUiThread { result.success(bytes) }
                                    }
                                } catch (e: Exception) {
                                    runOnUiThread { result.success(null) }
                                }
                            }.start()
                        }
                    }
                    "toJpeg" -> {
                        // Any photo (HEIC too, Android 9+) as an upright JPEG.
                        val path = call.argument<String>("path") ?: ""
                        val maxSide = call.argument<Int>("maxSide") ?: 0
                        val quality = call.argument<Int>("quality") ?: 92
                        Thread {
                            try {
                                var bmp: Bitmap? = if (Build.VERSION.SDK_INT >= 28) {
                                    android.graphics.ImageDecoder.decodeBitmap(
                                        android.graphics.ImageDecoder.createSource(File(path))
                                    ) { d, info, _ ->
                                        d.allocator = android.graphics.ImageDecoder.ALLOCATOR_SOFTWARE
                                        val w = info.size.width
                                        val h = info.size.height
                                        val long = maxOf(w, h)
                                        if (maxSide in 1 until long) {
                                            val k = maxSide.toDouble() / long
                                            d.setTargetSize(maxOf(1, (w * k).toInt()), maxOf(1, (h * k).toInt()))
                                        }
                                    }
                                } else {
                                    android.graphics.BitmapFactory.decodeFile(path)
                                }
                                if (bmp == null) {
                                    runOnUiThread { result.success(null) }
                                } else {
                                    val out = ByteArrayOutputStream()
                                    bmp.compress(Bitmap.CompressFormat.JPEG, quality, out)
                                    bmp.recycle()
                                    val bytes = out.toByteArray()
                                    runOnUiThread { result.success(bytes) }
                                }
                            } catch (e: Exception) {
                                runOnUiThread { result.success(null) }
                            }
                        }.start()
                    }
                    "openGallery" -> {
                        // The phone's gallery app (whichever it is).
                        try {
                            val i = Intent.makeMainSelectorActivity(Intent.ACTION_MAIN, Intent.CATEGORY_APP_GALLERY)
                            i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            startActivity(i)
                            result.success(true)
                        } catch (e: Exception) {
                            try {
                                val v = Intent(Intent.ACTION_VIEW)
                                v.type = "image/*"
                                v.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                startActivity(v)
                                result.success(true)
                            } catch (e2: Exception) {
                                result.success(false)
                            }
                        }
                    }
                    "openUrl" -> {
                        val url = call.argument<String>("url") ?: ""
                        if (!url.startsWith("https://")) {
                            result.success(false)
                        } else {
                            try {
                                startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url)))
                                result.success(true)
                            } catch (e: Exception) {
                                result.success(false)
                            }
                        }
                    }
                    else -> result.notImplemented()
                }
            }
        // PDF pages as pictures (see lib/services/pdf_pages.dart).
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "localroll/pdf")
            .setMethodCallHandler { call, result ->
                val path = call.argument<String>("path")
                if (path == null) {
                    result.error("arg", "path missing", null)
                    return@setMethodCallHandler
                }
                Thread {
                    try {
                        val out: Any? = when (call.method) {
                            "count" -> pdfPageCount(path)
                            "render" -> pdfRender(path, call.argument<Int>("page") ?: 0, call.argument<Int>("width") ?: 1080)
                            else -> null
                        }
                        runOnUiThread { if (out == null) result.notImplemented() else result.success(out) }
                    } catch (e: Throwable) {
                        runOnUiThread { result.error("pdf", e.toString(), null) }
                    }
                }.start()
            }
        // A part of a video with the drawings laid in (see lib/services/clip_maker.dart).
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "localroll/clip")
            .setMethodCallHandler { call, result ->
                if (call.method != "make") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                val input = call.argument<String>("input")
                val output = call.argument<String>("output")
                if (input == null || output == null) {
                    result.error("arg", "input / output missing", null)
                    return@setMethodCallHandler
                }
                val start = (call.argument<Number>("startMs") ?: 0).toLong()
                val end = (call.argument<Number>("endMs") ?: 0).toLong()
                val overlays = call.argument<List<Map<String, Any?>>>("overlays") ?: listOf()
                val maxSide = (call.argument<Number>("maxSide") ?: 0).toInt()
                ClipMaker.make(this, input, output, start, end, overlays, maxSide) { err ->
                    runOnUiThread {
                        if (err == null) result.success(true) else result.error("clip", err, null)
                    }
                }
            }
        // Background transfer (see lib/services/background_transfer.dart).
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "localroll/background")
            .setMethodCallHandler { call, result ->
                val title = call.argument<String>("title") ?: "LocalRoll"
                val text = call.argument<String>("text") ?: ""
                when (call.method) {
                    "start" -> {
                        askForNotifications()
                        TransferService.start(this, call.argument<String>("channel") ?: title, title, text)
                        result.success("service")
                    }
                    "update" -> {
                        val fraction = call.argument<Double>("progress") ?: -1.0
                        val p = if (fraction < 0) -1 else (fraction * 100).toInt()
                        TransferService.update(this, title, text, p)
                        result.success(null)
                    }
                    "stop" -> {
                        TransferService.stop(this)
                        result.success(null)
                    }
                    // Android reads originals in place (no temporary copy), but
                    // report free space anyway so the app can warn early.
                    "freeSpace" -> result.success(StatFs(filesDir.path).availableBytes)
                    "assetSize" -> result.success(-1L)
                    "assetSizes" -> {
                        val ids = call.argument<List<String>>("ids") ?: emptyList()
                        Thread {
                            val sizes = assetSizes(ids)
                            runOnUiThread { result.success(sizes) }
                        }.start()
                    }
                    "battery" -> {
                        val bm = getSystemService(BATTERY_SERVICE) as BatteryManager
                        result.success(
                            mapOf(
                                "level" to bm.getIntProperty(BatteryManager.BATTERY_PROPERTY_CAPACITY),
                                "charging" to (Build.VERSION.SDK_INT >= 23 && bm.isCharging),
                            )
                        )
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private val pdfLock = Any()

    private fun <T> withPdf(path: String, f: (PdfRenderer) -> T): T = synchronized(pdfLock) {
        val fd = ParcelFileDescriptor.open(File(path), ParcelFileDescriptor.MODE_READ_ONLY)
        try {
            val r = PdfRenderer(fd)
            try {
                f(r)
            } finally {
                r.close()
            }
        } finally {
            fd.close()
        }
    }

    private fun pdfPageCount(path: String): Int = withPdf(path) { it.pageCount }

    /** One page as a JPEG [width] pixels wide (white paper behind it). */
    private fun pdfRender(path: String, index: Int, width: Int): ByteArray = withPdf(path) { r ->
        val page = r.openPage(index.coerceIn(0, r.pageCount - 1))
        try {
            val w = width.coerceIn(64, 2400)
            val h = (w.toLong() * page.height / maxOf(page.width, 1)).toInt().coerceIn(1, 6000)
            val bmp = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
            bmp.eraseColor(Color.WHITE)
            page.render(bmp, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)
            val bos = ByteArrayOutputStream()
            bmp.compress(Bitmap.CompressFormat.JPEG, 88, bos)
            bmp.recycle()
            bos.toByteArray()
        } finally {
            page.close()
        }
    }

    /** Byte sizes from MediaStore, 500 ids per query. */
    private fun assetSizes(ids: List<String>): Map<String, Long> {
        val out = HashMap<String, Long>()
        val uri = MediaStore.Files.getContentUri("external")
        for (chunk in ids.chunked(500)) {
            val sel = "${MediaStore.MediaColumns._ID} IN (${chunk.joinToString(",") { "?" }})"
            try {
                contentResolver.query(
                    uri,
                    arrayOf(MediaStore.MediaColumns._ID, MediaStore.MediaColumns.SIZE),
                    sel,
                    chunk.toTypedArray(),
                    null,
                )?.use { c ->
                    while (c.moveToNext()) out[c.getLong(0).toString()] = c.getLong(1)
                }
            } catch (e: Exception) {
            }
        }
        return out
    }

    /** Android 13+: without this the progress notification is hidden (the transfer still runs). */
    private fun askForNotifications() {
        if (Build.VERSION.SDK_INT >= 33 &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 7001)
        }
    }
}
