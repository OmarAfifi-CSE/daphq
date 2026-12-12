package com.omarafifi.daphq

import android.content.Context
import android.content.Intent
import android.provider.DocumentsContract
import androidx.core.content.FileProvider
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.File

class NativeFolderHandler(context: Context, messenger: BinaryMessenger) {
    private val appContext: Context = context.applicationContext
    private val methodChannel = MethodChannel(messenger, "com.omarafifi.daphq/file_manager")

    init {
        methodChannel.setMethodCallHandler { call, result ->
            if (call.method == "openFolder") {
                val path = call.argument<String>("path")
                if (path != null) {
                    val success = openFolder(path)
                    if (success) result.success(true) 
                    else result.error("UNAVAILABLE", "Could not open folder", null)
                } else {
                    result.error("INVALID_ARGUMENT", "Path is null", null)
                }
            } else {
                result.notImplemented()
            }
        }
    }

    fun destroy() {
        methodChannel.setMethodCallHandler(null)
    }

    private fun openFolder(path: String): Boolean {
        return try {
            val rawFile = File(path)
            val targetDir = if (rawFile.isFile) rawFile.parentFile ?: rawFile else rawFile
            if (!targetDir.exists()) return false
            val targetPath = targetDir.absolutePath

            val intent = Intent(Intent.ACTION_VIEW)
            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)

            if (targetPath.startsWith("/storage/emulated/0")) {
                val rel = targetPath.removePrefix("/storage/emulated/0").trim('/')
                val docId = if (rel.isEmpty()) "primary:" else "primary:$rel"
                val safUri = DocumentsContract.buildDocumentUri(
                    "com.android.externalstorage.documents",
                    docId,
                )
                intent.setDataAndType(safUri, "vnd.android.document/directory")
                try {
                    appContext.startActivity(intent)
                    return true
                } catch (_: Exception) {
                }
            }

            val uri = FileProvider.getUriForFile(appContext, "${appContext.packageName}.fileProvider", targetDir)
            intent.setDataAndType(uri, "vnd.android.document/directory")
            try {
                appContext.startActivity(intent)
                return true
            } catch (_: Exception) {
            }

            intent.setDataAndType(uri, "*/*")
            appContext.startActivity(intent)
            true
        } catch (_: Exception) {
            false
        }
    }
}
