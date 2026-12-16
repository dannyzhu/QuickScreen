package com.quickscreen.tv.web

import com.quickscreen.tv.config.WallpaperItem
import java.nio.file.Files
import java.nio.file.Path
import java.nio.file.StandardCopyOption
import java.util.UUID

class MediaStorageException(message: String) : IllegalArgumentException(message)

class MediaStorageService(
    private val mediaDir: Path,
    val maxLogoBytes: Long = 5L * 1024L * 1024L,
    val maxWallpaperBytes: Long = 8L * 1024L * 1024L,
    val maxWallpaperCount: Int = 20,
) {
    init {
        Files.createDirectories(mediaDir)
    }

    fun saveLogo(bytes: ByteArray, originalFileName: String?, contentType: String?): String {
        if (bytes.isEmpty() || bytes.size.toLong() > maxLogoBytes) {
            throw MediaStorageException("Logo file size must be between 1 byte and 5 MB")
        }
        val ext = detectLogoExtension(bytes, originalFileName, contentType)
            ?: throw MediaStorageException("Unsupported logo format (expected PNG, WebP, or SVG)")

        val fileName = nextLogoFileName(ext)
        writeAtomic(mediaDir.resolve(fileName), bytes)
        removePreviousLogos(keepFileName = fileName)
        return "media/$fileName"
    }

    fun saveLogoFromFile(
        tempFile: Path,
        originalFileName: String?,
        contentType: String?,
        deferCleanup: Boolean = false,
    ): String {
        val size = Files.size(tempFile)
        if (size <= 0L || size > maxLogoBytes) {
            throw MediaStorageException("Logo file size must be between 1 byte and 5 MB")
        }
        val header = readHeaderBytes(tempFile, 512)
        val ext = detectLogoExtension(header, originalFileName, contentType)
            ?: throw MediaStorageException("Unsupported logo format (expected PNG, WebP, or SVG)")

        val fileName = nextLogoFileName(ext)
        moveIntoMediaDir(tempFile, mediaDir.resolve(fileName))
        if (!deferCleanup) {
            removePreviousLogos(keepFileName = fileName)
        }
        return "media/$fileName"
    }

    fun cleanupPreviousLogos(keepLogoPath: String?) {
        val keepFileName = keepLogoPath?.removePrefix("media/")?.takeIf { it.isNotBlank() }
        removePreviousLogos(keepFileName = keepFileName)
    }

    fun deleteLogo(currentLogoFile: String?) {
        if (!currentLogoFile.isNullOrBlank()) {
            val fileName = currentLogoFile.removePrefix("media/")
            resolveSafeMediaFile(fileName)?.let { Files.deleteIfExists(it) }
        }
        removePreviousLogos()
    }

    fun saveWallpaper(bytes: ByteArray, originalFileName: String?, contentType: String?): WallpaperItem {
        if (bytes.isEmpty() || bytes.size.toLong() > maxWallpaperBytes) {
            throw MediaStorageException("Wallpaper file size must be between 1 byte and 8 MB")
        }
        val ext = detectWallpaperExtension(bytes, originalFileName, contentType)
            ?: throw MediaStorageException("Unsupported wallpaper image format")

        val shortId = UUID.randomUUID().toString().replace("-", "").take(10)
        val id = "wp-$shortId"
        val fileName = "$id.$ext"
        writeAtomic(mediaDir.resolve(fileName), bytes)
        return WallpaperItem(id = id, file = "media/$fileName", label = deriveLabel(originalFileName, id))
    }

    fun saveWallpaperFromFile(tempFile: Path, originalFileName: String?, contentType: String?): WallpaperItem {
        val size = Files.size(tempFile)
        if (size <= 0L || size > maxWallpaperBytes) {
            throw MediaStorageException("Wallpaper file size must be between 1 byte and 8 MB")
        }
        val header = readHeaderBytes(tempFile, 64)
        val ext = detectWallpaperExtension(header, originalFileName, contentType)
            ?: throw MediaStorageException("Unsupported wallpaper image format")

        val shortId = UUID.randomUUID().toString().replace("-", "").take(10)
        val id = "wp-$shortId"
        val fileName = "$id.$ext"
        moveIntoMediaDir(tempFile, mediaDir.resolve(fileName))
        return WallpaperItem(id = id, file = "media/$fileName", label = deriveLabel(originalFileName, id))
    }

    fun deleteMediaFile(relativeMediaPath: String) {
        if (relativeMediaPath.startsWith("builtin://")) return
        val fileName = relativeMediaPath.removePrefix("media/")
        resolveSafeMediaFile(fileName)?.let { Files.deleteIfExists(it) }
    }

    fun resolveSafeMediaFile(fileName: String): Path? {
        if (fileName.isBlank() || fileName.contains('/') || fileName.contains('\\') || fileName == "." || fileName == "..") {
            return null
        }
        val root = mediaDir.toAbsolutePath().normalize()
        val resolved = root.resolve(fileName).normalize()
        return if (resolved.parent == root) resolved else null
    }

    private fun nextLogoFileName(ext: String): String {
        val shortId = UUID.randomUUID().toString().replace("-", "").take(10)
        return "logo-$shortId.$ext"
    }

    private fun isManagedLogoFileName(name: String): Boolean {
        if (name.endsWith(".tmp", ignoreCase = true)) return false
        val lower = name.lowercase()
        val hasAllowedExt = lower.endsWith(".png") || lower.endsWith(".webp") || lower.endsWith(".svg")
        if (!hasAllowedExt) return false
        val base = lower.substringBeforeLast('.')
        return base == "logo" || (base.startsWith("logo-") && base.length > "logo-".length)
    }

    private fun removePreviousLogos(keepFileName: String? = null) {
        if (!Files.isDirectory(mediaDir)) return
        Files.list(mediaDir).use { stream ->
            stream
                .filter { Files.isRegularFile(it) }
                .forEach { entry ->
                    val name = entry.fileName?.toString() ?: return@forEach
                    if (name != keepFileName && isManagedLogoFileName(name)) {
                        Files.deleteIfExists(entry)
                    }
                }
        }
    }

    private fun deriveLabel(originalFileName: String?, fallbackId: String): String =
        originalFileName
            ?.substringAfterLast('/')
            ?.substringAfterLast('\\')
            ?.substringBeforeLast('.')
            ?.trim()
            ?.takeIf { it.isNotEmpty() }
            ?.take(60)
            ?: fallbackId

    private fun readHeaderBytes(path: Path, maxLen: Int): ByteArray {
        val buf = ByteArray(maxLen)
        Files.newInputStream(path).use { input ->
            val n = input.read(buf)
            return if (n <= 0) ByteArray(0) else buf.copyOf(n)
        }
    }

    private fun moveIntoMediaDir(src: Path, target: Path) {
        Files.createDirectories(mediaDir)
        val tmp = target.resolveSibling("${target.fileName}.tmp")
        try {
            Files.copy(src, tmp, StandardCopyOption.REPLACE_EXISTING)
            Files.move(tmp, target, StandardCopyOption.REPLACE_EXISTING)
        } finally {
            Files.deleteIfExists(tmp)
        }
    }

    private fun writeAtomic(target: Path, bytes: ByteArray) {
        Files.createDirectories(mediaDir)
        val tmp = target.resolveSibling("${target.fileName}.tmp")
        Files.write(tmp, bytes)
        Files.move(tmp, target, StandardCopyOption.REPLACE_EXISTING)
    }

    private fun detectLogoExtension(bytes: ByteArray, fileName: String?, contentType: String?): String? {
        if (isPng(bytes)) return "png"
        if (isWebp(bytes)) return "webp"
        val header = String(bytes.copyOf(minOf(bytes.size, 256))).trimStart()
        if (header.startsWith("<svg") || (header.startsWith("<?xml") && header.contains("<svg"))) {
            return "svg"
        }
        val lower = (contentType ?: fileName ?: "").lowercase()
        return when {
            lower.contains("png") -> "png"
            lower.contains("webp") -> "webp"
            lower.contains("svg") -> "svg"
            else -> null
        }
    }

    private fun detectWallpaperExtension(bytes: ByteArray, fileName: String?, contentType: String?): String? {
        if (isPng(bytes)) return "png"
        if (isJpeg(bytes)) return "jpg"
        if (isWebp(bytes)) return "webp"
        val lower = (contentType ?: fileName ?: "").lowercase()
        return when {
            lower.contains("webp") -> "webp"
            lower.contains("png") -> "png"
            lower.contains("jpeg") || lower.contains("jpg") -> "jpg"
            else -> null
        }
    }

    private fun isPng(b: ByteArray): Boolean =
        b.size >= 4 && b[0] == 0x89.toByte() && b[1] == 0x50.toByte() && b[2] == 0x4E.toByte() && b[3] == 0x47.toByte()

    private fun isJpeg(b: ByteArray): Boolean =
        b.size >= 3 && b[0] == 0xFF.toByte() && b[1] == 0xD8.toByte() && b[2] == 0xFF.toByte()

    private fun isWebp(b: ByteArray): Boolean =
        b.size >= 12 &&
            b[0] == 'R'.code.toByte() && b[1] == 'I'.code.toByte() && b[2] == 'F'.code.toByte() && b[3] == 'F'.code.toByte() &&
            b[8] == 'W'.code.toByte() && b[9] == 'E'.code.toByte() && b[10] == 'B'.code.toByte() && b[11] == 'P'.code.toByte()
}
