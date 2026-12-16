package com.quickscreen.tv.backup

import java.io.ByteArrayOutputStream
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.charset.StandardCharsets
import java.nio.file.Files
import java.nio.file.Path
import java.security.MessageDigest
import java.security.cert.CertificateFactory
import java.util.Locale
import java.util.zip.ZipFile

data class ApkValidationResult(
    val isValid: Boolean,
    val detectedPackageName: String? = null,
    val detectedVersionCode: Long? = null,
    val hasV2OrV3Signature: Boolean = false,
    val detectedSignerCertSha256: List<String> = emptyList(),
    val errorCode: String? = null,
    val error: String? = null,
)

class ApkUpdateValidator(
    private val expectedPackageName: String = "com.quickscreen.tv",
    private val maxApkBytes: Long = 150L * 1024L * 1024L,
    private val minVersionCode: Long = 1L,
    private val requireSignatureBlock: Boolean = true,
    private val installedVersionCode: Long? = null,
    private val allowSameVersion: Boolean = false,
    private val expectedSignerCertSha256: Set<String>? = null,
) {
    private data class ManifestMetadata(
        val packageName: String?,
        val versionCode: Long?,
    )

    private data class SigningBlockInfo(
        val hasV2OrV3: Boolean,
        val certSha256List: List<String>,
    )

    fun validate(apkPath: Path): ApkValidationResult {
        if (!Files.isRegularFile(apkPath)) {
            return ApkValidationResult(
                isValid = false,
                errorCode = "FILE_MISSING",
                error = "APK file does not exist",
            )
        }

        val fileSize = Files.size(apkPath)
        if (fileSize < 22 || fileSize > maxApkBytes) {
            return ApkValidationResult(
                isValid = false,
                errorCode = "FILE_SIZE_INVALID",
                error = "APK file size out of range ($fileSize bytes)",
            )
        }

        val magic = ByteArray(4)
        Files.newInputStream(apkPath).use { stream ->
            if (stream.read(magic) != 4) {
                return ApkValidationResult(
                    isValid = false,
                    errorCode = "INVALID_ARCHIVE",
                    error = "Failed to read APK header",
                )
            }
        }
        if (magic[0] != 0x50.toByte() || magic[1] != 0x4B.toByte() || magic[2] != 0x03.toByte() || magic[3] != 0x04.toByte()) {
            return ApkValidationResult(
                isValid = false,
                errorCode = "INVALID_ARCHIVE",
                error = "Invalid APK magic bytes (not a ZIP archive)",
            )
        }

        val sigInfo = inspectApkSigningBlock(apkPath, fileSize)
        val hasV2OrV3 = sigInfo.hasV2OrV3

        return try {
            ZipFile(apkPath.toFile()).use { zip ->
                val manifestEntry = zip.getEntry("AndroidManifest.xml")
                    ?: return ApkValidationResult(
                        isValid = false,
                        errorCode = "INVALID_APK_STRUCTURE",
                        error = "Missing AndroidManifest.xml in APK",
                    )

                val hasDex = zip.entries().asSequence().any { entry ->
                    entry.name == "classes.dex" || (entry.name.startsWith("classes") && entry.name.endsWith(".dex"))
                }
                if (!hasDex) {
                    return ApkValidationResult(
                        isValid = false,
                        errorCode = "INVALID_APK_STRUCTURE",
                        error = "Missing classes.dex in APK",
                    )
                }

                val manifestBytes = zip.getInputStream(manifestEntry).use { input ->
                    val out = ByteArrayOutputStream()
                    val buf = ByteArray(8192)
                    var total = 0
                    while (true) {
                        val n = input.read(buf)
                        if (n < 0) break
                        total += n
                        if (total > 2 * 1024 * 1024) {
                            return ApkValidationResult(
                                isValid = false,
                                errorCode = "INVALID_APK_STRUCTURE",
                                error = "AndroidManifest.xml exceeds maximum size",
                            )
                        }
                        out.write(buf, 0, n)
                    }
                    out.toByteArray()
                }

                val detectedCerts = if (sigInfo.certSha256List.isNotEmpty()) {
                    sigInfo.certSha256List
                } else if (!requireSignatureBlock) {
                    extractJarSignerCertSha256(zip)
                } else {
                    emptyList()
                }

                val metadata = parseManifestMetadata(manifestBytes)
                    ?: return ApkValidationResult(
                        isValid = false,
                        hasV2OrV3Signature = hasV2OrV3,
                        detectedSignerCertSha256 = detectedCerts,
                        errorCode = "INVALID_MANIFEST",
                        error = "Invalid binary AndroidManifest.xml (missing manifest element)",
                    )

                val detectedPkg = metadata.packageName
                if (detectedPkg != expectedPackageName) {
                    return ApkValidationResult(
                        isValid = false,
                        detectedPackageName = detectedPkg,
                        detectedVersionCode = metadata.versionCode,
                        hasV2OrV3Signature = hasV2OrV3,
                        detectedSignerCertSha256 = detectedCerts,
                        errorCode = "PACKAGE_MISMATCH",
                        error = "APK manifest package mismatch: expected '$expectedPackageName', found '${detectedPkg ?: "missing"}'",
                    )
                }

                val detectedVersionCode = metadata.versionCode
                if (detectedVersionCode == null || detectedVersionCode < minVersionCode) {
                    return ApkValidationResult(
                        isValid = false,
                        detectedPackageName = detectedPkg,
                        detectedVersionCode = detectedVersionCode,
                        hasV2OrV3Signature = hasV2OrV3,
                        detectedSignerCertSha256 = detectedCerts,
                        errorCode = "VERSION_INVALID",
                        error = "APK versionCode invalid or lower than required ($detectedVersionCode < $minVersionCode)",
                    )
                }

                if (installedVersionCode != null) {
                    if (detectedVersionCode < installedVersionCode) {
                        return ApkValidationResult(
                            isValid = false,
                            detectedPackageName = detectedPkg,
                            detectedVersionCode = detectedVersionCode,
                            hasV2OrV3Signature = hasV2OrV3,
                            detectedSignerCertSha256 = detectedCerts,
                            errorCode = "VERSION_DOWNGRADE",
                            error = "APK versionCode ($detectedVersionCode) is lower than installed version ($installedVersionCode)",
                        )
                    }
                    if (!allowSameVersion && detectedVersionCode == installedVersionCode) {
                        return ApkValidationResult(
                            isValid = false,
                            detectedPackageName = detectedPkg,
                            detectedVersionCode = detectedVersionCode,
                            hasV2OrV3Signature = hasV2OrV3,
                            detectedSignerCertSha256 = detectedCerts,
                            errorCode = "VERSION_SAME",
                            error = "APK versionCode ($detectedVersionCode) is identical to installed version ($installedVersionCode)",
                        )
                    }
                }

                if (requireSignatureBlock && !hasV2OrV3) {
                    return ApkValidationResult(
                        isValid = false,
                        detectedPackageName = detectedPkg,
                        detectedVersionCode = detectedVersionCode,
                        hasV2OrV3Signature = false,
                        detectedSignerCertSha256 = detectedCerts,
                        errorCode = "SIGNATURE_MISSING",
                        error = "APK missing APK Signature Scheme v2/v3 signing block",
                    )
                }

                val normalizedExpected = expectedSignerCertSha256
                    ?.map { normalizeFingerprint(it) }
                    ?.filter { it.isNotEmpty() }
                    ?.toSet()
                if (!normalizedExpected.isNullOrEmpty()) {
                    val matched = detectedCerts.any { it in normalizedExpected }
                    if (!matched) {
                        return ApkValidationResult(
                            isValid = false,
                            detectedPackageName = detectedPkg,
                            detectedVersionCode = detectedVersionCode,
                            hasV2OrV3Signature = hasV2OrV3,
                            detectedSignerCertSha256 = detectedCerts,
                            errorCode = "SIGNATURE_MISMATCH",
                            error = "APK signing certificate does not match the currently installed app",
                        )
                    }
                }

                ApkValidationResult(
                    isValid = true,
                    detectedPackageName = detectedPkg,
                    detectedVersionCode = detectedVersionCode,
                    hasV2OrV3Signature = hasV2OrV3,
                    detectedSignerCertSha256 = detectedCerts,
                )
            }
        } catch (e: Exception) {
            ApkValidationResult(
                isValid = false,
                errorCode = "CORRUPT_ARCHIVE",
                error = "Corrupt APK archive: ${e.message}",
            )
        }
    }

    /**
     * Parses binary AXML chunks to extract the exact `package` and `android:versionCode` attributes
     * from the root `<manifest>` start element (never relying on a raw string pool scan).
     */
    private fun parseManifestMetadata(data: ByteArray): ManifestMetadata? {
        if (data.size < 16) return null
        val buf = ByteBuffer.wrap(data).order(ByteOrder.LITTLE_ENDIAN)
        val xmlType = buf.getShort(0).toInt() and 0xFFFF
        val xmlHeaderSize = buf.getShort(2).toInt() and 0xFFFF
        val xmlTotalSize = buf.getInt(4)
        if (xmlType != RES_XML_TYPE || xmlHeaderSize < 8 || xmlHeaderSize >= data.size) {
            return null
        }
        val limit = minOf(data.size, if (xmlTotalSize > 0) xmlTotalSize else data.size)

        var stringPool: List<String>? = null
        var resourceMap: IntArray = IntArray(0)
        var offset = xmlHeaderSize

        while (offset + 8 <= limit) {
            val chunkType = buf.getShort(offset).toInt() and 0xFFFF
            val chunkHeaderSize = buf.getShort(offset + 2).toInt() and 0xFFFF
            val chunkSize = buf.getInt(offset + 4)
            if (chunkHeaderSize < 8 || chunkSize < chunkHeaderSize || offset + chunkSize > limit) {
                return null
            }

            when (chunkType) {
                RES_STRING_POOL_TYPE -> {
                    stringPool = parseStringPoolChunk(data, buf, offset, chunkHeaderSize, chunkSize)
                        ?: return null
                }

                RES_XML_RESOURCE_MAP_TYPE -> {
                    val count = (chunkSize - chunkHeaderSize) / 4
                    resourceMap = IntArray(count) { i ->
                        buf.getInt(offset + chunkHeaderSize + i * 4)
                    }
                }

                RES_XML_START_ELEMENT_TYPE -> {
                    val pool = stringPool ?: return null
                    if (offset + chunkHeaderSize + 20 > offset + chunkSize) return null
                    val extBase = offset + chunkHeaderSize
                    val elemNameIdx = buf.getInt(extBase + 4)
                    val elemName = pool.getOrNull(elemNameIdx) ?: return null
                    if (elemName != "manifest") {
                        return null
                    }

                    val attrStart = buf.getShort(extBase + 8).toInt() and 0xFFFF
                    val attrSize = buf.getShort(extBase + 10).toInt() and 0xFFFF
                    val attrCount = buf.getShort(extBase + 12).toInt() and 0xFFFF
                    if (attrSize < 20) return null

                    val attrsBase = extBase + attrStart
                    if (attrsBase + attrCount * attrSize > offset + chunkSize) return null

                    var packageName: String? = null
                    var versionCodeLow: Long? = null
                    var versionCodeMajor: Long? = null

                    for (i in 0 until attrCount) {
                        val attrOff = attrsBase + i * attrSize
                        val attrNsIdx = buf.getInt(attrOff)
                        val attrNameIdx = buf.getInt(attrOff + 4)
                        val rawValueIdx = buf.getInt(attrOff + 8)
                        val dataType = data[attrOff + 15].toInt() and 0xFF
                        val typedData = buf.getInt(attrOff + 16)

                        val attrName = pool.getOrNull(attrNameIdx)
                        val attrNs = if (attrNsIdx >= 0) pool.getOrNull(attrNsIdx) else null
                        val attrResId = if (attrNameIdx in resourceMap.indices) resourceMap[attrNameIdx] else 0

                        if (attrName == "package" && attrNs.isNullOrEmpty()) {
                            packageName = when {
                                rawValueIdx >= 0 -> pool.getOrNull(rawValueIdx)
                                dataType == TYPE_STRING -> pool.getOrNull(typedData)
                                else -> null
                            }
                        } else if (attrResId == ATTR_VERSION_CODE || attrName == "versionCode") {
                            versionCodeLow = when (dataType) {
                                TYPE_INT_DEC, TYPE_INT_HEX -> typedData.toLong() and 0xFFFFFFFFL
                                TYPE_STRING -> pool.getOrNull(typedData)?.toLongOrNull()
                                else -> if (rawValueIdx >= 0) pool.getOrNull(rawValueIdx)?.toLongOrNull() else null
                            }
                        } else if (attrResId == ATTR_VERSION_CODE_MAJOR || attrName == "versionCodeMajor") {
                            if (dataType == TYPE_INT_DEC || dataType == TYPE_INT_HEX) {
                                versionCodeMajor = typedData.toLong() and 0xFFFFFFFFL
                            }
                        }
                    }

                    val combinedVersionCode = versionCodeLow?.let { low ->
                        val major = versionCodeMajor ?: 0L
                        (major shl 32) or (low and 0xFFFFFFFFL)
                    }
                    return ManifestMetadata(packageName = packageName, versionCode = combinedVersionCode)
                }
            }

            offset += chunkSize
        }

        return null
    }

    private fun parseStringPoolChunk(
        data: ByteArray,
        buf: ByteBuffer,
        poolOffset: Int,
        poolHeaderSize: Int,
        poolChunkSize: Int,
    ): List<String>? {
        if (poolHeaderSize < 28) return null
        val stringCount = buf.getInt(poolOffset + 8)
        val flags = buf.getInt(poolOffset + 16)
        val stringsStart = buf.getInt(poolOffset + 20)
        if (stringCount < 0 || stringCount > 65536) return null

        val isUtf8 = (flags and (1 shl 8)) != 0
        val offsetsBase = poolOffset + poolHeaderSize
        val stringsDataBase = poolOffset + stringsStart
        val chunkEnd = poolOffset + poolChunkSize
        if (offsetsBase + stringCount * 4 > chunkEnd || stringsDataBase > chunkEnd) return null

        val result = ArrayList<String>(stringCount)
        for (i in 0 until stringCount) {
            val relOffset = buf.getInt(offsetsBase + i * 4)
            var pos = stringsDataBase + relOffset
            if (pos < stringsDataBase || pos >= chunkEnd) {
                result += ""
                continue
            }

            if (isUtf8) {
                val c1 = data[pos].toInt() and 0xFF
                pos += if ((c1 and 0x80) != 0) 2 else 1
                if (pos >= chunkEnd) {
                    result += ""
                    continue
                }
                val b1 = data[pos].toInt() and 0xFF
                val byteLen = if ((b1 and 0x80) != 0 && pos + 1 < chunkEnd) {
                    val b2 = data[pos + 1].toInt() and 0xFF
                    pos += 2
                    ((b1 and 0x7F) shl 8) or b2
                } else {
                    pos += 1
                    b1
                }
                if (pos + byteLen > chunkEnd) {
                    result += ""
                    continue
                }
                result += String(data, pos, byteLen, StandardCharsets.UTF_8)
            } else {
                if (pos + 2 > chunkEnd) {
                    result += ""
                    continue
                }
                val first = buf.getShort(pos).toInt() and 0xFFFF
                val charLen = if ((first and 0x8000) != 0 && pos + 4 <= chunkEnd) {
                    val second = buf.getShort(pos + 2).toInt() and 0xFFFF
                    pos += 4
                    ((first and 0x7FFF) shl 16) or second
                } else {
                    pos += 2
                    first
                }
                val byteLen = charLen * 2
                if (pos + byteLen > chunkEnd) {
                    result += ""
                    continue
                }
                result += String(data, pos, byteLen, StandardCharsets.UTF_16LE)
            }
        }
        return result
    }

    /**
     * Inspects the APK Signing Block directly preceding the ZIP Central Directory, verifying presence of
     * APK Signature Scheme v2 (0x7109871a), v3 (0xf05368c0), or v3.1 (0x1b93ad61) blocks and extracting
     * lowercase hex SHA-256 fingerprints of all embedded X.509 signer certificates.
     */
    private fun inspectApkSigningBlock(apkPath: Path, fileSize: Long): SigningBlockInfo {
        return runCatching {
            RandomAccessFile(apkPath.toFile(), "r").use { raf ->
                val maxTail = minOf(fileSize, 65_557L).toInt()
                val tailStart = fileSize - maxTail
                val tail = ByteArray(maxTail)
                raf.seek(tailStart)
                raf.readFully(tail)

                var eocdRel = -1
                for (i in maxTail - 22 downTo 0) {
                    if (
                        tail[i] == 0x50.toByte() &&
                        tail[i + 1] == 0x4B.toByte() &&
                        tail[i + 2] == 0x05.toByte() &&
                        tail[i + 3] == 0x06.toByte()
                    ) {
                        val commentLen = (tail[i + 20].toInt() and 0xFF) or ((tail[i + 21].toInt() and 0xFF) shl 8)
                        if (i + 22 + commentLen == maxTail) {
                            eocdRel = i
                            break
                        }
                    }
                }
                if (eocdRel < 0) return SigningBlockInfo(false, emptyList())

                val tailBuf = ByteBuffer.wrap(tail).order(ByteOrder.LITTLE_ENDIAN)
                val cdOffset = tailBuf.getInt(eocdRel + 16).toLong() and 0xFFFFFFFFL
                if (cdOffset < 32L || cdOffset > tailStart + eocdRel) return SigningBlockInfo(false, emptyList())

                val footer = ByteArray(24)
                raf.seek(cdOffset - 24L)
                raf.readFully(footer)
                val magicStr = String(footer, 8, 16, StandardCharsets.US_ASCII)
                if (magicStr != APK_SIG_BLOCK_MAGIC) return SigningBlockInfo(false, emptyList())

                val footerSize = ByteBuffer.wrap(footer, 0, 8).order(ByteOrder.LITTLE_ENDIAN).long
                if (footerSize < 24L || footerSize > 16L * 1024L * 1024L) return SigningBlockInfo(false, emptyList())

                val blockStart = cdOffset - footerSize - 8L
                if (blockStart < 0L) return SigningBlockInfo(false, emptyList())

                val headerBuf = ByteArray(8)
                raf.seek(blockStart)
                raf.readFully(headerBuf)
                val headerSize = ByteBuffer.wrap(headerBuf).order(ByteOrder.LITTLE_ENDIAN).long
                if (headerSize != footerSize) return SigningBlockInfo(false, emptyList())

                val pairsEnd = cdOffset - 24L
                var pos = blockStart + 8L
                val pairHeader = ByteArray(12)
                var hasV2OrV3 = false
                val certs = LinkedHashSet<String>()

                while (pos + 12L <= pairsEnd) {
                    raf.seek(pos)
                    raf.readFully(pairHeader)
                    val pBuf = ByteBuffer.wrap(pairHeader).order(ByteOrder.LITTLE_ENDIAN)
                    val pairLen = pBuf.long
                    val pairId = pBuf.int
                    if (pairLen < 4L || pos + 8L + pairLen > pairsEnd) {
                        return SigningBlockInfo(false, emptyList())
                    }
                    val valueLen = pairLen - 4L
                    if (
                        valueLen > 0L &&
                        (pairId == APK_SIG_V2_BLOCK_ID || pairId == APK_SIG_V3_BLOCK_ID || pairId == APK_SIG_V31_BLOCK_ID)
                    ) {
                        hasV2OrV3 = true
                        if (valueLen <= MAX_SIG_PAIR_VALUE_BYTES) {
                            val payload = ByteArray(valueLen.toInt())
                            raf.readFully(payload)
                            certs.addAll(parseV2OrV3SignerCerts(payload))
                        }
                    }
                    pos += 8L + pairLen
                }
                SigningBlockInfo(hasV2OrV3 = hasV2OrV3, certSha256List = certs.toList())
            }
        }.getOrDefault(SigningBlockInfo(false, emptyList()))
    }

    private fun parseV2OrV3SignerCerts(payload: ByteArray): List<String> {
        if (payload.size < 4) return emptyList()
        val buf = ByteBuffer.wrap(payload).order(ByteOrder.LITTLE_ENDIAN)
        val signersSlice = readLengthPrefixedSlice(buf) ?: return emptyList()
        val certs = LinkedHashSet<String>()
        while (signersSlice.hasRemaining()) {
            val signerSlice = readLengthPrefixedSlice(signersSlice) ?: break
            val signedDataSlice = readLengthPrefixedSlice(signerSlice) ?: continue
            // signed_data begins with [digests (len-prefixed)] [certificates (len-prefixed)] in v2, v3, and v3.1
            if (readLengthPrefixedSlice(signedDataSlice) == null) continue
            val certsSlice = readLengthPrefixedSlice(signedDataSlice) ?: continue
            while (certsSlice.hasRemaining()) {
                val certSlice = readLengthPrefixedSlice(certsSlice) ?: break
                val certBytes = ByteArray(certSlice.remaining())
                certSlice.get(certBytes)
                if (certBytes.isNotEmpty()) {
                    certs += sha256Hex(certBytes)
                }
            }
        }
        return certs.toList()
    }

    private fun readLengthPrefixedSlice(buf: ByteBuffer): ByteBuffer? {
        if (buf.remaining() < 4) return null
        val len = buf.int
        if (len < 0 || len > buf.remaining()) return null
        val start = buf.position()
        val slice = buf.duplicate().order(ByteOrder.LITTLE_ENDIAN)
        slice.position(start)
        slice.limit(start + len)
        buf.position(start + len)
        return slice
    }

    private fun extractJarSignerCertSha256(zip: ZipFile): List<String> {
        val certs = LinkedHashSet<String>()
        val factory = runCatching { CertificateFactory.getInstance("X.509") }.getOrNull() ?: return emptyList()
        val entries = zip.entries()
        while (entries.hasMoreElements()) {
            val entry = entries.nextElement()
            val upper = entry.name.uppercase(Locale.ROOT)
            if (
                !entry.isDirectory &&
                upper.startsWith("META-INF/") &&
                !upper.substring("META-INF/".length).contains('/') &&
                (upper.endsWith(".RSA") || upper.endsWith(".DSA") || upper.endsWith(".EC"))
            ) {
                runCatching {
                    zip.getInputStream(entry).use { input ->
                        val parsed = factory.generateCertificates(input)
                        for (cert in parsed) {
                            certs += sha256Hex(cert.encoded)
                        }
                    }
                }
            }
        }
        return certs.toList()
    }

    private fun normalizeFingerprint(fp: String): String =
        fp.trim().lowercase(Locale.ROOT).replace(":", "").replace(" ", "")

    private fun sha256Hex(bytes: ByteArray): String {
        val digest = MessageDigest.getInstance("SHA-256").digest(bytes)
        val sb = StringBuilder(digest.size * 2)
        for (b in digest) {
            sb.append(String.format(Locale.ROOT, "%02x", b.toInt() and 0xFF))
        }
        return sb.toString()
    }

    companion object {
        private const val RES_STRING_POOL_TYPE = 0x0001
        private const val RES_XML_TYPE = 0x0003
        private const val RES_XML_START_ELEMENT_TYPE = 0x0102
        private const val RES_XML_RESOURCE_MAP_TYPE = 0x0180

        private const val TYPE_STRING = 0x03
        private const val TYPE_INT_DEC = 0x10
        private const val TYPE_INT_HEX = 0x11

        private const val ATTR_VERSION_CODE = 0x0101021b
        private const val ATTR_VERSION_CODE_MAJOR = 0x01010576

        private const val APK_SIG_BLOCK_MAGIC = "APK Sig Block 42"
        private const val APK_SIG_V2_BLOCK_ID = 0x7109871a
        private const val APK_SIG_V3_BLOCK_ID = -0x0fac9740 // 0xf05368c0
        private const val APK_SIG_V31_BLOCK_ID = 0x1b93ad61
        private const val MAX_SIG_PAIR_VALUE_BYTES = 4L * 1024L * 1024L
    }
}
