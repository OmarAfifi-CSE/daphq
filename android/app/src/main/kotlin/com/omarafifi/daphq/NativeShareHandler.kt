package com.omarafifi.daphq

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.*
import org.json.JSONObject
import java.io.File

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

            var startSent = false
            suspend fun emitStartOnce() {
                if (startSent) return
                startSent = true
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
            }

            // Only show the loading spinner up front for large batches; single
            // or small local shares resolve zero-copy in ~1-3 ms with zero flash!
            if (uris.size > 20) {
                emitStartOnce()
            }

            uris.forEach { uri ->
                if (!isActive) return@launch // Stop processing if job was cancelled

                val meta = try {
                    AndroidUriPathResolver.queryUriMeta(appContext, uri)
                } catch (e: Exception) {
                    Log.w(TAG, "Failed to resolve shared file metadata: $e")
                    ResolvedUriMeta(displayName = "shared_file", sizeBytes = null)
                }

                try {
                    // Zero-copy fast path: resolve real readable local file directly
                    // without duplicating multi-GB files into cache.
                    val resolvedFile = AndroidUriPathResolver.tryResolveDirectReadableFile(
                        appContext,
                        uri,
                        meta,
                    ) ?: run {
                        emitStartOnce()
                        AndroidUriPathResolver.copyUriToIsolatedCache(
                            context = appContext,
                            uri = uri,
                            meta = meta,
                            cacheSubdir = "daphq_shared",
                            isCancelled = { !isActive },
                        )
                    }

                    if (!isActive) return@launch

                    // Send path to Flutter immediately
                    withContext(Dispatchers.Main) {
                        val path = resolvedFile.absolutePath
                        if (eventSink != null) {
                            eventSink?.success(path)
                        } else {
                            synchronized(pendingPaths) {
                                pendingPaths.add(path)
                            }
                        }
                    }
                } catch (e: CancellationException) {
                    throw e
                } catch (_: InterruptedException) {
                    return@launch
                } catch (e: Exception) {
                    if (!isActive) return@launch
                    // Plan T-015: a failed copy must reach the user — the
                    // "done" event alone would silently drop this file.
                    Log.w(TAG, "Failed to stage shared file ${meta.displayName}: $e")
                    val errorEvent = JSONObject().apply {
                        put("status", "error")
                        put("name", meta.displayName)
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

    private fun cancelCurrentShare() {
        shareJob?.cancel()
        shareJob = null
    }

    private fun cleanShareCache() {
        for (sub in arrayOf("daphq_shared", "daphq_picked")) {
            try {
                val dir = File(appContext.externalCacheDir ?: appContext.cacheDir, sub)
                if (dir.exists()) {
                    dir.deleteRecursively()
                }
            } catch (e: Exception) {
                Log.w(TAG, "Failed to clean $sub cache: $e")
            }
        }
    }

    fun notifyExternalProcessing(active: Boolean) {
        val statusEvent = JSONObject().apply {
            put("status", if (active) "start" else "done")
        }.toString()
        eventSink?.success(statusEvent)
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
}
