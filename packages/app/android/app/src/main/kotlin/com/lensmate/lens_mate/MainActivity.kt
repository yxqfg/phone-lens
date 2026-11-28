package com.lensmate.lens_mate

import android.content.ActivityNotFoundException
import android.content.Intent
import android.graphics.ImageFormat
import android.graphics.Rect
import android.graphics.YuvImage
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.OpenableColumns
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File

/**
 * LensMate native JPEG encoder.
 *
 * `lensmate/jpeg.encode` turns a YUV_420_888 frame (already compacted to
 * dense Y / U / V planes on the Dart side) into a JPEG using Android's
 * system libjpeg via YuvImage — ~10-20ms per 720p frame, vs 100ms+ for the
 * pure-Dart fallback. Output stays sensor-oriented; the receiver rotates it
 * (the phone reports the rotation via the stream handshake).
 *
 * `lensmate/openwith.open` shows the system app chooser for a downloaded
 * work-directory file — see [openWithChooser] for why the open_filex plugin
 * can't be used for this.
 *
 * `lensmate/filepicker.pickFiles` opens the Storage Access Framework document
 * picker and returns name + bytes for each chosen file.
 */
class MainActivity : FlutterActivity() {
    private val channelName = "lensmate/jpeg"
    private val openWithChannel = "lensmate/openwith"
    private val filePickerChannel = "lensmate/filepicker"

    /** In-flight SAF pick; one at a time (a second request supersedes the first). */
    private var pendingPick: MethodChannel.Result? = null
    private var pendingPickMultiple = false

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val handler = Handler(Looper.getMainLooper())
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName).setMethodCallHandler { call, result ->
            when (call.method) {
                "ping" -> result.success(true)
                "encode" -> {
                    val args = call.arguments as? Map<*, *>
                    val w = (args?.get("w") as? Number)?.toInt() ?: 0
                    val h = (args?.get("h") as? Number)?.toInt() ?: 0
                    val quality = (args?.get("quality") as? Number)?.toInt() ?: 60
                    val target = (args?.get("target") as? Number)?.toInt() ?: 0
                    val y = (args?.get("y") as? ByteArray)
                    val u = (args?.get("u") as? ByteArray)
                    val v = (args?.get("v") as? ByteArray)
                    if (w <= 0 || h <= 0 || y == null || u == null || v == null) {
                        result.error("BAD_FRAME", "invalid yuv planes", null)
                        return@setMethodCallHandler
                    }
                    handler.post {
                        try {
                            val out = encodeJpeg(w, h, quality, target, y, u, v)
                            result.success(out)
                        } catch (e: Exception) {
                            result.error("ENCODE_FAILED", e.message, null)
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, openWithChannel).setMethodCallHandler { call, result ->
            when (call.method) {
                "open" -> {
                    val args = call.arguments as? Map<*, *>
                    val path = args?.get("path") as? String
                    val mime = (args?.get("mime") as? String) ?: "*/*"
                    val file = path?.let { File(it) }
                    if (file == null || !file.exists()) {
                        result.error("NO_FILE", "file not found: $path", null)
                        return@setMethodCallHandler
                    }
                    try {
                        openWithChooser(file, mime)
                        result.success(true)
                    } catch (e: ActivityNotFoundException) {
                        result.error("NO_APP", e.message, null)
                    } catch (e: Exception) {
                        result.error("OPEN_FAILED", e.message, null)
                    }
                }
                else -> result.notImplemented()
            }
        }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, filePickerChannel).setMethodCallHandler { call, result ->
            when (call.method) {
                "pickFiles" -> {
                    if (pendingPick != null) {
                        // A previous picker is still on screen; fail the new call
                        // rather than resolve the old result with the wrong data.
                        result.error("BUSY", "a file picker is already open", null)
                        return@setMethodCallHandler
                    }
                    val args = call.arguments as? Map<*, *>
                    pendingPickMultiple = (args?.get("multiple") as? Boolean) ?: true
                    pendingPick = result
                    val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                        addCategory(Intent.CATEGORY_OPENABLE)
                        type = "*/*"
                        if (pendingPickMultiple) {
                            putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
                        }
                    }
                    try {
                        startActivityForResult(intent, REQ_PICK_FILES)
                    } catch (e: ActivityNotFoundException) {
                        pendingPick = null
                        result.error("NO_PICKER", "no document picker available: ${e.message}", null)
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode != REQ_PICK_FILES) {
            super.onActivityResult(requestCode, resultCode, data)
            return
        }
        val result = pendingPick ?: return
        pendingPick = null
        if (resultCode != RESULT_OK || data == null) {
            result.success(emptyList<Map<String, Any>>()) // user cancelled
            return
        }
        try {
            val uris = mutableListOf<Uri>()
            val clip = data.clipData
            if (clip != null) {
                for (i in 0 until clip.itemCount) uris.add(clip.getItemAt(i).uri)
            } else {
                data.data?.let { uris.add(it) }
            }
            val out = mutableListOf<Map<String, Any>>()
            for (uri in uris) {
                val name = displayNameOf(uri) ?: "file"
                val bytes = contentResolver.openInputStream(uri)?.use { it.readBytes() } ?: continue
                out.add(mapOf("name" to name, "bytes" to bytes))
            }
            result.success(out)
        } catch (e: Exception) {
            result.error("READ_FAILED", e.message, null)
        }
    }

    /** Display name for a SAF document URI (falls back to the last path segment). */
    private fun displayNameOf(uri: Uri): String? {
        contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { c ->
            if (c.moveToFirst()) {
                val idx = c.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                if (idx >= 0) return c.getString(idx)
            }
        }
        return uri.lastPathSegment
    }

    private companion object {
        const val REQ_PICK_FILES = 0x4C31
    }

    /**
     * ACTION_VIEW wrapped in an explicit chooser. A bare startActivity lets
     * the ROM decide, and Flyme auto-registers default apps — an untyped
     * file is silently opened by whatever it picked (a novel reader, a CAD
     * viewer) with no list shown. createChooser bypasses default-app
     * resolution on every ROM. The content URI reuses open_filex's merged
     * FileProvider (all roots exposed), so any app-private path is shareable;
     * createChooser migrates the read grant onto the chooser intent.
     */
    private fun openWithChooser(file: File, mime: String) {
        val uri = FileProvider.getUriForFile(this, "$packageName.fileProvider.com.crazecoder.openfile", file)
        val view = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, mime)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        startActivity(Intent.createChooser(view, "选择打开方式"))
    }

    /**
     * YUV→NV21→JPEG with integer downscaling: the raw sensor frame is far
     * too large for a framing preview (1080p JPEGs at q70 run 300-500KB and
     * wreck the stream), so [target] bounds the LONG edge — a scale factor
     * of 2-4 lands a 1080p stream at a crisp ~540×360 preview frame.
     */
    private fun encodeJpeg(w: Int, h: Int, quality: Int, target: Int, y: ByteArray, u: ByteArray, v: ByteArray): ByteArray {
        val uvW = (w + 1) shr 1
        val uvH = (h + 1) shr 1
        val scale = if (target > 0) maxOf(1, (maxOf(w, h) + target - 1) / target) else 1
        val dw = w / scale
        val dh = h / scale
        val duvW = (dw + 1) shr 1
        val duvH = (dh + 1) shr 1
        // NV21 layout: full Y plane, then interleaved V U (2 bytes per chroma sample).
        val nv21 = ByteArray(dw * dh + duvW * duvH * 2)
        var p = 0
        for (row in 0 until dh) {
            val sy = row * scale
            val yBase = sy * w
            for (col in 0 until dw) {
                nv21[p++] = y[yBase + col * scale]
            }
        }
        for (row in 0 until duvH) {
            val sy = row * scale
            val uvBase = sy * uvW
            for (col in 0 until duvW) {
                val i = uvBase + col * scale
                nv21[p++] = v[i]
                nv21[p++] = u[i]
            }
        }
        val image = YuvImage(nv21, ImageFormat.NV21, dw, dh, null)
        val out = ByteArrayOutputStream()
        image.compressToJpeg(Rect(0, 0, dw, dh), quality, out)
        return out.toByteArray()
    }
}
