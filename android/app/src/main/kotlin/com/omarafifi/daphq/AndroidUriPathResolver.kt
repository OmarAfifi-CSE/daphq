package com.omarafifi.daphq

import android.content.ContentUris
import android.content.Context
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.DocumentsContract
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.system.Os
import android.util.Log
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.IOException
import java.security.MessageDigest

private const val RESOLVER_TAG = "AndroidUriPathResolver"

data class ResolvedUriMeta(
    val displayName: String,
    val sizeBytes: Long?,
)

/**
 * Resolves Android `content://` and `file://` URIs directly to readable local
 * shared-storage [File] paths whenever safely verifiable (zero-copy, ~1 ms),
 * falling back to an isolated cache copy only for cloud/virtual/private URIs.
 *
 * Safety invariant: every direct path MUST pass a 5-point gate (shared storage
 * root containment, exists+readable, exact size match, exact filename match,
 * and live [FileInputStream] probe). Real user files are NEVER modified or
 * deleted by any cache cleanup path.
 */
object AndroidUriPathResolver {
    private val safeVolumeRegex = Regex("^[A-Za-z0-9._-]+$")
    private val trailingNumericIdRegex = Regex("^\\d+$")
    private val syntheticNumericFilenameRegex = Regex("^\\d+(\\.[^.]+)?$")
    private val androidUserPrefixRegex = Regex(
        "^/(?:mnt/(?:user|pass_through|installer)/(\\d+)/emulated/(\\d+)|data/media/(\\d+)|storage/emulated/(\\d+))/(.*)$",
    )

    private fun isPhotoPickerUri(uri: Uri): Boolean {
        val authority = uri.authority ?: ""
        val path = uri.path ?: ""
        return authority == MediaStore.AUTHORITY &&
            (path.contains("/picker/") || path.contains("/picker_get_content/"))
    }

    fun sanitizeFileName(name: String?): String {
        val stripped = (name ?: "")
            .replace(Regex("[/\\\\\\x00]"), "_")
            .trim()
        return if (stripped.isEmpty() || stripped == "." || stripped == "..") {
            "shared_file"
        } else {
            stripped
        }
    }

    fun queryUriMeta(context: Context, uri: Uri): ResolvedUriMeta {
        var displayName: String? = null
        var sizeBytes: Long? = null

        if (uri.scheme == "content") {
            try {
                context.contentResolver.query(
                    uri,
                    arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE),
                    null,
                    null,
                    null,
                )?.use { cursor ->
                    if (cursor.moveToFirst()) {
                        val nameIdx = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                        if (nameIdx != -1) {
                            displayName = cursor.getString(nameIdx)?.takeIf { it.isNotBlank() }
                        }
                        val sizeIdx = cursor.getColumnIndex(OpenableColumns.SIZE)
                        if (sizeIdx != -1 && !cursor.isNull(sizeIdx)) {
                            val rawSize = cursor.getLong(sizeIdx)
                            if (rawSize >= 0L) sizeBytes = rawSize
                        }
                    }
                }
            } catch (e: Exception) {
                Log.w(RESOLVER_TAG, "OpenableColumns query failed for $uri: $e")
            }
        } else if (uri.scheme == "file") {
            val rawPath = uri.path
            if (!rawPath.isNullOrBlank()) {
                val f = File(rawPath)
                displayName = f.name
                if (f.exists() && f.isFile) {
                    sizeBytes = f.length()
                }
            }
        }

        if (displayName.isNullOrBlank()) {
            val segment = uri.lastPathSegment ?: uri.path
            displayName = segment
                ?.substringAfterLast('/')
                ?.substringAfterLast(':')
                ?.takeIf { it.isNotBlank() }
        }

        return ResolvedUriMeta(
            displayName = sanitizeFileName(displayName),
            sizeBytes = sizeBytes,
        )
    }

    /**
     * Attempts to resolve [uri] to a real readable file on shared storage with
     * zero byte copying. Returns `null` if the URI is cloud-backed, transcoded,
     * app-private, renamed virtually, or not directly readable by this UID.
     */
    fun tryResolveDirectReadableFile(
        context: Context,
        uri: Uri,
        meta: ResolvedUriMeta,
    ): File? {
        // 1. Direct file:// URI
        if (uri.scheme == "file") {
            val p = uri.path ?: return null
            return validateDirectCandidate(File(p), meta, allowSyntheticNameOverride = false)
        }
        if (uri.scheme != "content") return null

        val allowPhotoPickerRealName = isPhotoPickerUri(uri) &&
            syntheticNumericFilenameRegex.matches(meta.displayName)

        // 2. DocumentsContract providers (ExternalStorage, Downloads, Media)
        resolveViaDocumentsContract(context, uri, meta)?.let { return it }

        // 3. Direct MediaStore / Android 13-16 Photo Picker query
        resolveViaMediaStore(context, uri, meta, allowPhotoPickerRealName)?.let { return it }

        // 4. Kernel FD readlink fallback (works across OEM Galleries & File Managers)
        resolveViaProcSelfFd(context, uri, meta, allowPhotoPickerRealName)?.let { return it }

        return null
    }

    /**
     * Streams [uri] into an isolated deterministic cache bucket
     * (`<cacheDir>/<cacheSubdir>/<sha256_16>/<displayName>`) with a 1 MB copy
     * buffer. Cleans up any partial copy if [isCancelled] returns true or on
     * error.
     */
    fun copyUriToIsolatedCache(
        context: Context,
        uri: Uri,
        meta: ResolvedUriMeta,
        cacheSubdir: String,
        isCancelled: () -> Boolean = { false },
    ): File {
        val baseCacheDir = File(context.externalCacheDir ?: context.cacheDir, cacheSubdir)
        if (!baseCacheDir.exists()) baseCacheDir.mkdirs()
        val canonicalCachePrefix = baseCacheDir.canonicalPath + File.separator

        val uriBucket = sha256HexPrefix(uri.toString(), 16)
        val bucketDir = File(baseCacheDir, uriBucket)
        if (!bucketDir.exists()) bucketDir.mkdirs()
        if (!bucketDir.canonicalPath.startsWith(canonicalCachePrefix)) {
            throw SecurityException("Unsafe staging bucket rejected")
        }

        val canonicalBucketPrefix = bucketDir.canonicalPath + File.separator
        val candidate = File(bucketDir, meta.displayName)
        if (!candidate.canonicalPath.startsWith(canonicalBucketPrefix)) {
            throw SecurityException("Unsafe staged filename rejected: ${meta.displayName}")
        }

        try {
            val input = context.contentResolver.openInputStream(uri)
                ?: throw IOException("Unable to open input stream for URI")
            input.use { stream ->
                FileOutputStream(candidate).use { output ->
                    val buffer = ByteArray(1024 * 1024)
                    while (true) {
                        if (isCancelled()) {
                            throw InterruptedException("URI staging cancelled")
                        }
                        val bytesRead = stream.read(buffer)
                        if (bytesRead == -1) break
                        output.write(buffer, 0, bytesRead)
                    }
                }
            }
            if (isCancelled()) {
                throw InterruptedException("URI staging cancelled")
            }
            return candidate
        } catch (t: Throwable) {
            try {
                candidate.delete()
                bucketDir.delete()
            } catch (_: Exception) {}
            throw t
        }
    }

    private fun resolveViaDocumentsContract(
        context: Context,
        uri: Uri,
        meta: ResolvedUriMeta,
    ): File? {
        if (!DocumentsContract.isDocumentUri(context, uri)) return null
        val authority = uri.authority ?: return null
        val docId = try {
            DocumentsContract.getDocumentId(uri)
        } catch (_: Exception) {
            return null
        } ?: return null

        when (authority) {
            "com.android.externalstorage.documents" -> {
                val colonIdx = docId.indexOf(':')
                if (colonIdx <= 0) return null
                val volume = docId.substring(0, colonIdx)
                val rel = docId.substring(colonIdx + 1)
                if (hasTraversalSegments(rel)) return null
                val candidate = if (volume.equals("primary", ignoreCase = true)) {
                    File(Environment.getExternalStorageDirectory(), rel)
                } else if (safeVolumeRegex.matches(volume) && !volume.equals("self", ignoreCase = true)) {
                    File("/storage/$volume", rel)
                } else {
                    return null
                }
                return validateDirectCandidate(candidate, meta)
            }

            "com.android.providers.downloads.documents" -> {
                if (docId.startsWith("raw:")) {
                    val rawPath = docId.removePrefix("raw:")
                    if (hasTraversalSegments(rawPath)) return null
                    return validateDirectCandidate(File(rawPath), meta)
                }
                val numericId = docId.removePrefix("msf:").toLongOrNull() ?: return null
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    queryMediaStoreRowForFile(
                        context = context,
                        contentUri = MediaStore.Downloads.EXTERNAL_CONTENT_URI,
                        selection = "${MediaStore.MediaColumns._ID} = ?",
                        selectionArgs = arrayOf(numericId.toString()),
                        meta = meta,
                    )?.let { return it }
                }
                val publicUri = ContentUris.withAppendedId(
                    Uri.parse("content://downloads/public_downloads"),
                    numericId,
                )
                return queryMediaStoreRowForFile(context, publicUri, null, null, meta)
            }

            "com.android.providers.media.documents" -> {
                val colonIdx = docId.indexOf(':')
                if (colonIdx <= 0) return null
                val type = docId.substring(0, colonIdx)
                val id = docId.substring(colonIdx + 1)
                if (!trailingNumericIdRegex.matches(id)) return null
                val tableUri = when (type) {
                    "image" -> MediaStore.Images.Media.EXTERNAL_CONTENT_URI
                    "video" -> MediaStore.Video.Media.EXTERNAL_CONTENT_URI
                    "audio" -> MediaStore.Audio.Media.EXTERNAL_CONTENT_URI
                    else -> MediaStore.Files.getContentUri("external")
                }
                return queryMediaStoreRowForFile(
                    context = context,
                    contentUri = tableUri,
                    selection = "${MediaStore.MediaColumns._ID} = ?",
                    selectionArgs = arrayOf(id),
                    meta = meta,
                )
            }
        }
        return null
    }

    private fun resolveViaMediaStore(
        context: Context,
        uri: Uri,
        meta: ResolvedUriMeta,
        allowSyntheticNameOverride: Boolean,
    ): File? {
        // Direct query on the URI itself (works for content://media/external/... and OEM MediaStore URIs)
        queryMediaStoreRowForFile(
            context,
            uri,
            null,
            null,
            meta,
            allowSyntheticNameOverride = allowSyntheticNameOverride,
        )?.let { return it }

        // Android 13-16 Photo Picker URIs: content://media/picker/.../<media_id>
        if (isPhotoPickerUri(uri)) {
            val lastSeg = uri.lastPathSegment
            if (lastSeg != null && trailingNumericIdRegex.matches(lastSeg)) {
                return queryMediaStoreRowForFile(
                    context = context,
                    contentUri = MediaStore.Files.getContentUri("external"),
                    selection = "${MediaStore.MediaColumns._ID} = ?",
                    selectionArgs = arrayOf(lastSeg),
                    meta = meta,
                    allowSyntheticNameOverride = allowSyntheticNameOverride,
                )
            }
        }
        return null
    }

    private fun queryMediaStoreRowForFile(
        context: Context,
        contentUri: Uri,
        selection: String?,
        selectionArgs: Array<String>?,
        meta: ResolvedUriMeta,
        allowSyntheticNameOverride: Boolean = false,
    ): File? {
        val projection = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            arrayOf(
                MediaStore.MediaColumns.DATA,
                MediaStore.MediaColumns.RELATIVE_PATH,
                MediaStore.MediaColumns.DISPLAY_NAME,
            )
        } else {
            arrayOf(MediaStore.MediaColumns.DATA)
        }

        try {
            context.contentResolver.query(
                contentUri,
                projection,
                selection,
                selectionArgs,
                null,
            )?.use { cursor ->
                if (!cursor.moveToFirst()) return null

                val dataIdx = cursor.getColumnIndex(MediaStore.MediaColumns.DATA)
                if (dataIdx != -1) {
                    val rawPath = cursor.getString(dataIdx)
                    if (!rawPath.isNullOrBlank() && !hasTraversalSegments(rawPath)) {
                        validateDirectCandidate(
                            File(rawPath),
                            meta,
                            allowSyntheticNameOverride = allowSyntheticNameOverride,
                        )?.let { return it }
                    }
                }

                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    val relIdx = cursor.getColumnIndex(MediaStore.MediaColumns.RELATIVE_PATH)
                    val nameIdx = cursor.getColumnIndex(MediaStore.MediaColumns.DISPLAY_NAME)
                    if (relIdx != -1 && nameIdx != -1) {
                        val rel = cursor.getString(relIdx)
                        val name = cursor.getString(nameIdx)
                        if (!rel.isNullOrBlank() && !name.isNullOrBlank() &&
                            !hasTraversalSegments(rel) && !hasTraversalSegments(name)
                        ) {
                            val candidate = File(
                                File(Environment.getExternalStorageDirectory(), rel),
                                name,
                            )
                            validateDirectCandidate(
                                candidate,
                                meta,
                                allowSyntheticNameOverride = allowSyntheticNameOverride,
                            )?.let { return it }
                        }
                    }
                }
            }
        } catch (_: Exception) {
            // Provider does not expose MediaStore columns; fall through cleanly.
        }
        return null
    }

    private fun resolveViaProcSelfFd(
        context: Context,
        uri: Uri,
        meta: ResolvedUriMeta,
        allowSyntheticNameOverride: Boolean,
    ): File? {
        return try {
            context.contentResolver.openFileDescriptor(uri, "r")?.use { pfd ->
                val rawLink = Os.readlink("/proc/self/fd/${pfd.fd}")
                if (rawLink.isNullOrBlank() || rawLink.startsWith("pipe:") || rawLink.startsWith("socket:")) {
                    return null
                }
                val normalized = normalizeAndroidSharedPath(rawLink) ?: return null
                if (hasTraversalSegments(normalized)) return null
                validateDirectCandidate(
                    File(normalized),
                    meta,
                    allowSyntheticNameOverride = allowSyntheticNameOverride,
                )
            }
        } catch (_: Exception) {
            null
        }
    }

    private fun normalizeAndroidSharedPath(rawPath: String): String? {
        val cleaned = rawPath.removeSuffix(" (deleted)")
        if (cleaned != rawPath) return null

        val primaryRoot = Environment.getExternalStorageDirectory().path.trimEnd('/')
        val activeUserId = primaryRoot.substringAfterLast('/', "0")

        val userMatch = androidUserPrefixRegex.matchEntire(cleaned)
        if (userMatch != null) {
            val uid = userMatch.groupValues[2].ifEmpty {
                userMatch.groupValues[3].ifEmpty { userMatch.groupValues[4] }
            }
            val rel = userMatch.groupValues[5]
            if (uid == activeUserId && rel.isNotEmpty()) {
                return "$primaryRoot/$rel"
            }
            return null
        }

        if (cleaned.startsWith("/mnt/media_rw/")) {
            val rest = cleaned.removePrefix("/mnt/media_rw/")
            val slashIdx = rest.indexOf('/')
            if (slashIdx > 0) {
                val vol = rest.substring(0, slashIdx)
                if (safeVolumeRegex.matches(vol)) {
                    return "/storage/$vol/${rest.substring(slashIdx + 1)}"
                }
            }
        }
        if (cleaned.startsWith("/storage/")) {
            return cleaned
        }
        return null
    }

    /**
     * 5-point safety gate ensuring [candidate] is a real, unmodified, directly
     * readable shared-storage file with exact size & filename parity.
     */
    private fun validateDirectCandidate(
        candidate: File,
        meta: ResolvedUriMeta,
        allowSyntheticNameOverride: Boolean = false,
    ): File? {
        return try {
            val canonical = candidate.canonicalFile
            val canonicalPath = canonical.path
            if (!isAllowedSharedStoragePath(canonicalPath)) return null
            if (!canonical.exists() || !canonical.isFile || !canonical.canRead()) return null

            // Exact filename parity prevents regressions vs OpenableColumns.DISPLAY_NAME.
            // Exception: Android 13-16 Photo Picker emits synthetic numeric aliases
            // (e.g. `1000012345.mp4`), where the real disk name is strictly better
            // once exact byte size is verified below.
            if (canonical.name != meta.displayName) {
                if (!allowSyntheticNameOverride || meta.sizeBytes == null) {
                    return null
                }
            }

            // Exact size parity rejects transcoded / edited / virtual streams
            if (meta.sizeBytes != null && canonical.length() != meta.sizeBytes) return null

            // Verify live read open under our UID (guarantees Dart Isolate File.open() succeeds)
            FileInputStream(canonical).use { fis ->
                if (canonical.length() > 0L) {
                    if (fis.read() == -1) return null
                }
            }
            canonical
        } catch (_: Exception) {
            null
        }
    }

    private fun isAllowedSharedStoragePath(canonicalPath: String): Boolean {
        val primaryCanonical = try {
            Environment.getExternalStorageDirectory().canonicalPath.trimEnd('/')
        } catch (_: Exception) {
            "/storage/emulated/0"
        }
        if (canonicalPath.startsWith("$primaryCanonical/")) return true
        if (canonicalPath.startsWith("/storage/emulated/0/")) return true
        if (canonicalPath.startsWith("/storage/")) {
            val rest = canonicalPath.removePrefix("/storage/")
            val slashIdx = rest.indexOf('/')
            if (slashIdx > 0) {
                val vol = rest.substring(0, slashIdx)
                if (vol != "self" && vol != "emulated" && safeVolumeRegex.matches(vol)) {
                    return true
                }
            }
        }
        return false
    }

    private fun hasTraversalSegments(path: String): Boolean {
        if (path.contains('\u0000')) return true
        return path.split('/', '\\').any { it == ".." }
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
}
