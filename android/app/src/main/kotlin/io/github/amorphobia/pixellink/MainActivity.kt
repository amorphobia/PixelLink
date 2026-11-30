package io.github.amorphobia.pixellink

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Intent
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.IOException

class MainActivity : FlutterActivity() {
    private data class Export(val text: String, val result: MethodChannel.Result)
    private var pending: Export? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "org.pixellink/files")
            .setMethodCallHandler { call, result ->
                if (call.method != "exportLog") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                val text = call.argument<String>("text")
                if (text == null || text.length > 1024 * 1024) {
                    result.error("invalid_log", "Expected a diagnostic log within 1 MiB of text.", null)
                    return@setMethodCallHandler
                }
                if (pending != null) {
                    result.error("busy", "Another export is in progress.", null)
                    return@setMethodCallHandler
                }
                val name = call.argument<String>("name") ?: "PixelLink-log.txt"
                val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                    addCategory(Intent.CATEGORY_OPENABLE)
                    type = "text/plain"
                    putExtra(Intent.EXTRA_TITLE, name)
                }
                pending = Export(text, result)
                try {
                    startActivityForResult(intent, EXPORT_LOG)
                } catch (error: ActivityNotFoundException) {
                    pending = null
                    result.error("no_picker", error.localizedMessage, null)
                }
            }
    }

    @Deprecated("FlutterActivity forwards plugin activity results through this method.")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != EXPORT_LOG) return
        val export = pending ?: return
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null) {
            pending = null
            export.result.success(false)
            return
        }
        Thread {
            val failure = runCatching {
                val stream = contentResolver.openOutputStream(uri, "wt")
                    ?: throw IOException("Cannot open selected document")
                stream.bufferedWriter(Charsets.UTF_8).use { it.write(export.text) }
            }.exceptionOrNull()
            runOnUiThread {
                if (pending === export) {
                    pending = null
                    if (failure == null) export.result.success(true)
                    else export.result.error("write_failed", failure.localizedMessage, null)
                }
            }
        }.start()
    }

    override fun onDestroy() {
        pending?.result?.error("interrupted", "Activity closed during export.", null)
        pending = null
        super.onDestroy()
    }

    companion object {
        private const val EXPORT_LOG = 6701
    }
}
