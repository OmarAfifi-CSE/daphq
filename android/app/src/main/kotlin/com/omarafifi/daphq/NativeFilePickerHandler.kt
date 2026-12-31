package com.omarafifi.daphq

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.MediaStore
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.*
import java.util.concurrent.atomic.AtomicBoolean

private const val PICKER_TAG = "NativeFilePickerHandler"
private const val REQUEST_CODE_NATIVE_PICK = 62041

/**
 * Zero-copy Android native file/image/video picker.
 *
 * Uses Android's native `ACTION_OPEN_DOCUMENT` (for general files) and
 * `MediaStore.ACTION_PICK_IMAGES` on API 33+ (for Photos/Videos), then resolves
 * every selected URI directly to its real readable shared-storage path in ~1 ms
 * via [AndroidUriPathResolver.tryResolveDirectReadableFile] — avoiding
 * `file_picker`'s multi-GB cache duplication. Cloud/virtual/unreadable URIs
 * trigger [onSlowStagingChanged] and fall back seamlessly to an isolated
 * 1 MB-buffered copy in `daphq_picked/`.
 */
class NativeFilePickerHandler(
    activity: Activity,
    messenger: BinaryMessenger,
    private val onSlowStagingChanged: ((Boolean) -> Unit)? = null,
) {
    private var activityRef: Activity? = activity
    private val appContext = activity.applicationContext
    private val methodChannel = MethodChannel(messenger, "com.omarafifi.daphq/native_picker")
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    private var pendingResult: MethodChannel.Result? = null
    private var activeResolveJob: Job? = null

    init {
        methodChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "pickFiles" -> {
                    val type = call.argument<String>("type") ?: "any"
                    launchPicker(type, result)
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun launchPicker(type: String, result: MethodChannel.Result) {
        val activity = activityRef
        if (activity == null || activity.isFinishing || activity.isDestroyed) {
            result.error("NO_ACTIVITY", "Activity unavailable", null)
            return
        }
        if (pendingResult != null || activeResolveJob?.isActive == true) {
            result.error("ALREADY_ACTIVE", "File picker is already open", null)
            return
        }

        val intent = buildPickerIntent(type)
        pendingResult = result
        try {
            @Suppress("DEPRECATION")
            activity.startActivityForResult(intent, REQUEST_CODE_NATIVE_PICK)
        } catch (e: Exception) {
            // Fallback to ACTION_OPEN_DOCUMENT if ACTION_PICK_IMAGES is unavailable on OEM ROM.
            if (intent.action != Intent.ACTION_OPEN_DOCUMENT) {
                try {
                    val fallback = buildOpenDocumentIntent(type)
                    @Suppress("DEPRECATION")
                    activity.startActivityForResult(fallback, REQUEST_CODE_NATIVE_PICK)
                    return
                } catch (fallbackErr: Exception) {
                    Log.w(PICKER_TAG, "Fallback picker launch failed: $fallbackErr")
                }
            }
            pendingResult = null
            result.error("PICKER_LAUNCH_FAILED", e.message ?: "Could not open file picker", null)
        }
    }

    private fun buildPickerIntent(type: String): Intent {
        if ((type == "image" || type == "video") && Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            return Intent(MediaStore.ACTION_PICK_IMAGES).apply {
                this.type = if (type == "image") "image/*" else "video/*"
                putExtra(MediaStore.EXTRA_PICK_IMAGES_MAX, MediaStore.getPickImagesMaxLimit())
            }
        }
        return buildOpenDocumentIntent(type)
    }

    private fun buildOpenDocumentIntent(type: String): Intent {
        val mime = when (type) {
            "image" -> "image/*"
            "video" -> "video/*"
            else -> "*/*"
        }
        return Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            this.type = mime
            putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
        }
    }

    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != REQUEST_CODE_NATIVE_PICK) return false

        val callback = pendingResult ?: return true
        pendingResult = null

        if (resultCode != Activity.RESULT_OK || data == null) {
            callback.success(emptyList<String>())
            return true
        }

        val uris = mutableListOf<Uri>()
        val clip = data.clipData
        if (clip != null) {
            for (i in 0 until clip.itemCount) {
                clip.getItemAt(i)?.uri?.let { uris.add(it) }
            }
        }
        data.data?.let { uris.add(it) }
        val distinctUris = uris.distinct()

        if (distinctUris.isEmpty()) {
            callback.success(emptyList<String>())
            return true
        }

        val replied = AtomicBoolean(false)
        activeResolveJob = scope.launch {
            val resolvedPaths = mutableListOf<String>()
            var failedCount = 0
            var firstFailedName: String? = null
            var showedSlowSpinner = false

            try {
                for (uri in distinctUris) {
                    if (!isActive) break
                    var displayName = "selected file"
                    try {
                        val meta = AndroidUriPathResolver.queryUriMeta(appContext, uri)
                        displayName = meta.displayName
                        val directFile = AndroidUriPathResolver.tryResolveDirectReadableFile(
                            appContext,
                            uri,
                            meta,
                        )
                        if (directFile != null) {
                            resolvedPaths.add(directFile.absolutePath)
                        } else {
                            if (!showedSlowSpinner) {
                                showedSlowSpinner = true
                                withContext(Dispatchers.Main) {
                                    onSlowStagingChanged?.invoke(true)
                                }
                            }
                            val staged = AndroidUriPathResolver.copyUriToIsolatedCache(
                                context = appContext,
                                uri = uri,
                                meta = meta,
                                cacheSubdir = "daphq_picked",
                                isCancelled = { !isActive },
                            )
                            resolvedPaths.add(staged.absolutePath)
                        }
                    } catch (e: CancellationException) {
                        throw e
                    } catch (_: InterruptedException) {
                        break
                    } catch (e: Exception) {
                        failedCount++
                        if (firstFailedName == null) firstFailedName = displayName
                        Log.w(PICKER_TAG, "Failed to resolve picked URI $uri: $e")
                    }
                }
            } finally {
                withContext(Dispatchers.Main + NonCancellable) {
                    if (showedSlowSpinner) {
                        try {
                            onSlowStagingChanged?.invoke(false)
                        } catch (_: Exception) {}
                    }
                    if (replied.compareAndSet(false, true)) {
                        try {
                            if (resolvedPaths.isEmpty() && failedCount > 0) {
                                callback.error(
                                    "RESOLVE_FAILED",
                                    "Could not read \"${firstFailedName ?: "selected file"}\". Please try again.",
                                    null,
                                )
                            } else {
                                callback.success(resolvedPaths)
                            }
                        } catch (_: Exception) {}
                    }
                    activeResolveJob = null
                }
            }
        }
        return true
    }

    fun destroy() {
        activeResolveJob?.cancel()
        activeResolveJob = null
        scope.cancel()
        val pending = pendingResult
        pendingResult = null
        try {
            pending?.success(emptyList<String>())
        } catch (_: Exception) {}
        activityRef = null
        methodChannel.setMethodCallHandler(null)
    }
}
