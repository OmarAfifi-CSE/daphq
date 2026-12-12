package com.omarafifi.daphq

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.provider.OpenableColumns
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.*
import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.security.MessageDigest

private const val TAG = "NativeShareHandler"
private const val EXTRA_SHARE_CONSUMED = "com.omarafifi.daphq.SHARE_CONSUMED"

class NativeShareHandler(context: Context, messenger: BinaryMessenger) {
    private val appContext: Context = context.applicationContext
    private val methodChannel = MethodChannel(messenger, "com.omarafifi.daphq/share_manager")
    private val eventChannel = EventChannel(messenger, "com.omarafifi.daphq/share_stream")
    private var eventSink: EventChannel.EventSink? = null
    private val pendingPaths = mutableListOf<String>()
    var wasLaunchedFromShare = false
    
    private var shareJob: Job? = null
    @Volatile
    private var isFirstIntent = true
    private val shareScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    init {
        methodChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "wasLaunchedFromShare" -> result.success(wasLaunchedFromShare)
                "cancelShare" -> {
                    val prev = shareJob
                    prev?.cancel()
                    synchronized(pendingPaths) {
                        pendingPaths.clear()
                    }
                    val cancelledEvent = JSONObject().apply {
                        put("status", "cancelled")
                    }.toString()
                    eventSink?.success(cancelledEvent)
                    shareJob = shareScope.launch {
                        try {
                            prev?.join()
                        } catch (_: CancellationException) {}
                        cleanShareCache()
                    }
                    result.success(true)
                }
                "cleanShareCache" -> {
                    val prev = shareJob
                    if (prev == null || !prev.isActive) {
                        shareJob = shareScope.launch { cleanShareCache() }
                    }
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }

        eventChannel.setStreamHandler(
            object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    eventSink = events
                    synchronized(pendingPaths) {
                        pendingPaths.forEach { eventSink?.success(it) }
                        pendingPaths.clear()
                    }
                }
                override fun onCancel(arguments: Any?) {
                    eventSink = null
                }
            }
        )
    }

    fun handleIntent(intent: Intent?) {
        if (intent == null) return
        if (intent.getBooleanExtra(EXTRA_SHARE_CONSUMED, false)) return
        val action = intent.action

        if (Intent.ACTION_SEND == action || Intent.ACTION_SEND_MULTIPLE == action) {
            intent.putExtra(EXTRA_SHARE_CONSUMED, true)
            wasLaunchedFromShare = true
            val uris = mutableListOf<Uri>()

            // 1. Extract from ClipData
            val clipData = intent.clipData
            if (clipData != null) {
                for (i in 0 until clipData.itemCount) {
                    clipData.getItemAt(i).uri?.let { uris.add(it) }
                }
            }

            // 2. Extract from EXTRA_STREAM (List)
            try {
                if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.TIRAMISU) {
                    val uriList = intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java)
                    uriList?.let { uris.addAll(it) }
                } else {
                    @Suppress("DEPRECATION")
                    val uriList = intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM)
                    uriList?.let { uris.addAll(it) }
                }
            } catch (e: Exception) {
                // Not an array list
            }

            // 3. Extract from EXTRA_STREAM (Single)
            try {
                if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.TIRAMISU) {
                    val singleUri = intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
                    singleUri?.let { uris.add(it) }
                } else {
                    @Suppress("DEPRECATION")
                    val singleUri = intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM)
                    singleUri?.let { uris.add(it) }
                }
            } catch (e: Exception) {
                // Not a single Uri
            }

            if (uris.isNotEmpty()) {
                // Ensure unique URIs
                processUris(uris.distinct())
            }
        }
    }

    private fun processUris(uris: List<Uri>) {
        val previousJob = shareJob
        previousJob?.cancel()
        val shouldCleanFirst = isFirstIntent
        isFirstIntent = false

        shareJob = shareScope.launch {
            try {
                previousJob?.join()
            } catch (_: CancellationException) {}
            if (!isActive) return@launch
            if (shouldCleanFirst) {
                cleanShareCache()
            }
            val shareCacheDir = File(appContext.externalCacheDir ?: appContext.cacheDir, "daphq_shared")
            if (!shareCacheDir.exists()) shareCacheDir.mkdirs()
            val canonicalCachePrefix = shareCacheDir.canonicalPath + File.separator

            val startEvent = JSONObject().apply {
                put("status", "start")
                put("count", uris.size)
            }.toString()
            withContext(Dispatchers.Main) {
                if (eventSink != null) {
                    eventSink?.success(startEvent)
                } else {
                    synchronized(pendingPaths) {
                        pendingPaths.add(startEvent)
                    }
                }
            }

            uris.forEach { uri ->
                if (!isActive) return@launch // Stop processing if job was cancelled

                val rawName = try {
                    getFileName(uri) ?: "shared_file"
                } catch (e: Exception) {
                    Log.w(TAG, "Failed to resolve shared file name: $e")
                    "shared_file"
                }
                val originalName = sanitizeFileName(rawName)

                var destFile: File? = null
                var bucketDir: File? = null
                try {
                    // Isolate each shared URI in its own deterministic hash subdirectory
                    // instead of prepending a hash prefix to the filename itself, so the
                    // original filename is preserved verbatim while deduplicating re-shares
                    // and avoiding collisions between distinct URIs sharing a basename.
                    val uriBucket = sha256HexPrefix(uri.toString(), 16)
                    val targetBucketDir = File(shareCacheDir, uriBucket)
                    if (!targetBucketDir.exists()) targetBucketDir.mkdirs()
                    if (!targetBucketDir.canonicalPath.startsWith(canonicalCachePrefix)) {
                        throw SecurityException("Unsafe shared bucket rejected")
                    }
                    bucketDir = targetBucketDir
                    val canonicalBucketPrefix = targetBucketDir.canonicalPath + File.separator
                    val candidate = File(targetBucketDir, originalName)
                    if (!candidate.canonicalPath.startsWith(canonicalBucketPrefix)) {
                        throw SecurityException("Unsafe shared filename rejected: $originalName")
                    }
                    destFile = candidate

                    val input = appContext.contentResolver.openInputStream(uri)
                        ?: throw IOException("Unable to open input stream for shared URI")
                    input.use { stream ->
                        FileOutputStream(candidate).use { output ->
                            val buffer = ByteArray(64 * 1024)
                            while (true) {
                                ensureActive()
                                val bytesRead = stream.read(buffer)
                                if (bytesRead == -1) break
                                output.write(buffer, 0, bytesRead)
                            }
                        }
                    }

                    if (!isActive) {
                        candidate.delete() // Clean up if cancelled during copy
                        targetBucketDir.delete()
                        return@launch
                    }

                    // Send path to Flutter immediately
                    withContext(Dispatchers.Main) {
                        val path = candidate.absolutePath
                        if (eventSink != null) {
                            eventSink?.success(path)
                        } else {
                            synchronized(pendingPaths) {
                                pendingPaths.add(path)
                            }
                        }
                    }
                } catch (e: CancellationException) {
                    try {
                        destFile?.delete()
                        bucketDir?.delete()
                    } catch (_: Exception) {}
                    throw e
                } catch (e: Exception) {
                    try {
                        destFile?.delete()
                        bucketDir?.delete()
                    } catch (_: Exception) {}
                    if (!isActive) return@launch
                    // Plan T-015: a failed copy must reach the user — the
                    // "done" event alone would silently drop this file.
                    Log.w(TAG, "Failed to copy shared file $originalName: $e")
                    val errorEvent = JSONObject().apply {
                        put("status", "error")
                        put("name", originalName)
                    }.toString()
                    withContext(Dispatchers.Main) {
                        if (eventSink != null) {
                            eventSink?.success(errorEvent)
                        } else {
                            synchronized(pendingPaths) {
                                pendingPaths.add(errorEvent)
                            }
                        }
                    }
                }
            }

            // Notify Flutter that streaming is done
            if (isActive) {
                val doneEvent = JSONObject().apply {
                    put("status", "done")
                }.toString()
                withContext(Dispatchers.Main) {
                    if (eventSink != null) {
                        eventSink?.success(doneEvent)
                    } else {
                        synchronized(pendingPaths) {
                            pendingPaths.add(doneEvent)
                        }
                    }
                }
            }
        }
    }

    private fun sanitizeFileName(name: String): String {
        val stripped = name.replace(Regex("[/\\\\\\x00]"), "_").trim()
        return if (stripped.isEmpty() || stripped == "." || stripped == "..") {
            "shared_file"
        } else {
            stripped
        }
    }

    private fun cancelCurrentShare() {
        shareJob?.cancel()
        shareJob = null
    }

    private fun cleanShareCache() {
        try {
            val shareCacheDir = File(appContext.externalCacheDir ?: appContext.cacheDir, "daphq_shared")
            if (shareCacheDir.exists()) {
                shareCacheDir.deleteRecursively()
            }
        } catch (e: Exception) {
            Log.w(TAG, "Failed to clean share cache: $e")
        }
    }

    fun destroy() {
        cancelCurrentShare()
        shareScope.cancel()
        synchronized(pendingPaths) {
            pendingPaths.clear()
        }
        eventSink = null
        methodChannel.setMethodCallHandler(null)
        eventChannel.setStreamHandler(null)
    }

    private fun sha256HexPrefix(input: String, hexChars: Int): String {
        val digest = MessageDigest.getInstance("SHA-256").digest(input.toByteArray(Charsets.UTF_8))
        val out = StringBuilder(hexChars)
        for (byte in digest) {
            if (out.length >= hexChars) break
            val v = byte.toInt() and 0xFF
            out.append(Character.forDigit(v ushr 4, 16))
            if (out.length < hexChars) {
                out.append(Character.forDigit(v and 0x0F, 16))
            }
        }
        return out.toString()
    }

    private fun getFileName(uri: Uri): String? {
        var result: String? = null
        if (uri.scheme == "content") {
            try {
                appContext.contentResolver.query(
                    uri,
                    arrayOf(OpenableColumns.DISPLAY_NAME),
                    null,
                    null,
                    null
                )?.use { cursor ->
                    if (cursor.moveToFirst()) {
                        val index = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                        if (index != -1) {
                            result = cursor.getString(index)?.takeIf { it.isNotBlank() }
                        }
                    }
                }
            } catch (e: Exception) {
                Log.w(TAG, "ContentResolver DISPLAY_NAME query failed: $e")
            }
        }
        if (result.isNullOrBlank()) {
            val segment = uri.lastPathSegment ?: uri.path
            result = segment
                ?.substringAfterLast('/')
                ?.substringAfterLast(':')
                ?.takeIf { it.isNotBlank() }
        }
        return result
    }
}
