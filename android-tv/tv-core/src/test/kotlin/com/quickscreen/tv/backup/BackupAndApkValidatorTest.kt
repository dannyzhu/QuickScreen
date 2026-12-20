package com.quickscreen.tv.backup

import com.quickscreen.tv.config.BrandConfig
import com.quickscreen.tv.config.DisplayConfig
import com.quickscreen.tv.config.QuickScreenConfig
import com.quickscreen.tv.config.RoomConfig
import com.quickscreen.tv.config.SecurityConfig
import com.quickscreen.tv.config.SystemConfig
import com.quickscreen.tv.config.WallpaperItem
import com.quickscreen.tv.config.WallpapersConfig
import org.junit.jupiter.api.Assertions.assertArrayEquals
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertThrows
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.io.TempDir
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.charset.StandardCharsets
import java.nio.file.Files
import java.nio.file.Path
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

class BackupAndApkValidatorTest {
    @Test
    fun `HDR safe clone includes the gain but excludes private HEIC originals`(@TempDir tempDir: Path) {
        val id = "wp-0123456789"
        val item = WallpaperItem(id, "media/$id.hdr.jpg", "photo", 3.25f)
        val cfg = QuickScreenConfig(deviceId = "source", wallpapers = WallpapersConfig(
            items = listOf(item), hdrEnabled = false))
        val files = listOf("$id.hdr.jpg", "$id.heic", "$id.gain")
        files.forEach { Files.writeString(tempDir.resolve(it), it) }
        val backup = tempDir.resolve("copy.zip")
        val target = tempDir.resolve("target")
        val service = BackupArchiveService()
        service.exportBackup(cfg, tempDir, backup)
        val restored = service.importBackup(backup, target, QuickScreenConfig(deviceId = "new"), true)
        assertEquals(cfg.wallpapers, restored.wallpapers)
        files.filterNot { it.endsWith(".heic") }.forEach { assertEquals(it, Files.readString(target.resolve(it))) }
        assertFalse(Files.exists(target.resolve("$id.heic")))
        java.util.zip.ZipFile(backup.toFile()).use { assertTrue(it.getEntry("media/$id.heic") == null) }
        service.exportBackup(restored, target, tempDir.resolve("again.zip"))
        Files.delete(tempDir.resolve("$id.gain"))
        assertThrows(BackupArchiveException::class.java) { service.exportBackup(cfg, tempDir, backup) }
    }


    @Test
    fun `exports and imports qsbackup zip preserving room name when keepRoomName is true`(@TempDir tempDir: Path) {
        val sourceMedia = tempDir.resolve("src-media").also { Files.createDirectories(it) }
        val logoBytes = byteArrayOf(0x89.toByte(), 0x50, 0x4E, 0x47, 1, 2, 3, 4)
        val wpBytes = byteArrayOf(0xFF.toByte(), 0xD8.toByte(), 0xFF.toByte(), 0xE0.toByte(), 9, 8, 7)
        Files.write(sourceMedia.resolve("logo.png"), logoBytes)
        Files.write(sourceMedia.resolve("wp-1.jpg"), wpBytes)

        val sourceConfig = QuickScreenConfig(
            deviceId = "qs-room301",
            brand = BrandConfig(
                logoVisible = true,
                logoFile = "media/logo.png",
                logoHeightDp = 96,
                companyName = "Wujie Studio",
                titleFontSizeSp = 44,
            ),
            room = RoomConfig(
                roomName = "301 会议室",
                roomFontSizeSp = 28,
                customBroadcastName = "Room-301",
            ),
            display = DisplayConfig(
                layout = "immersive",
                cardTheme = "auto",
                infoAlign = "center",
                timeFontSizeSp = 72,
                dateFontSizeSp = 20,
            ),
            wallpapers = WallpapersConfig(
                fitMode = "contain",
                intervalSec = 30,
                items = listOf(WallpaperItem("wp-1", "media/wp-1.jpg", "Brand Poster")),
            ),
        )

        val backupZip = tempDir.resolve("room301.qsbackup.zip")
        val service = BackupArchiveService()
        service.exportBackup(sourceConfig, sourceMedia, backupZip)
        assertTrue(Files.isRegularFile(backupZip))

        val targetMedia = tempDir.resolve("dst-media").also { Files.createDirectories(it) }
        val targetCurrentConfig = QuickScreenConfig(
            deviceId = "qs-room302",
            room = RoomConfig(roomName = "302 观澜会议室", customBroadcastName = "Room-302"),
        )

        val importedKeep = service.importBackup(
            inputZip = backupZip,
            targetMediaDir = targetMedia,
            currentConfig = targetCurrentConfig,
            keepRoomName = true,
        )

        // Brand, style & media cloned
        assertEquals("Wujie Studio", importedKeep.brand.companyName)
        assertEquals(96, importedKeep.brand.logoHeightDp)
        assertEquals(44, importedKeep.brand.titleFontSizeSp)
        assertEquals("immersive", importedKeep.display.layout)
        assertEquals("center", importedKeep.display.infoAlign)
        assertEquals(72, importedKeep.display.timeFontSizeSp)
        assertEquals(20, importedKeep.display.dateFontSizeSp)
        assertEquals(28, importedKeep.room.roomFontSizeSp)
        assertArrayEquals(logoBytes, Files.readAllBytes(targetMedia.resolve("logo.png")))
        assertArrayEquals(wpBytes, Files.readAllBytes(targetMedia.resolve("wp-1.jpg")))

        // Target room identity and device ID preserved!
        assertEquals("qs-room302", importedKeep.deviceId)
        assertEquals("302 观澜会议室", importedKeep.room.roomName)
        assertEquals("Room-302", importedKeep.room.customBroadcastName)

        // With keepRoomName = false, source room name is applied while preserving target deviceId
        val targetMedia2 = tempDir.resolve("dst-media-2").also { Files.createDirectories(it) }
        val importedOverwrite = service.importBackup(
            inputZip = backupZip,
            targetMediaDir = targetMedia2,
            currentConfig = targetCurrentConfig,
            keepRoomName = false,
        )
        assertEquals("qs-room302", importedOverwrite.deviceId)
        assertEquals("301 会议室", importedOverwrite.room.roomName)
        assertEquals("Room-301", importedOverwrite.room.customBroadcastName)
    }

    @Test
    fun `blocks zip-slip path traversal attempts cleanly`(@TempDir tempDir: Path) {
        val maliciousZip = tempDir.resolve("malicious.qsbackup.zip")
        ZipOutputStream(Files.newOutputStream(maliciousZip)).use { zos ->
            zos.putNextEntry(ZipEntry("config.json"))
            zos.write("{}".toByteArray())
            zos.closeEntry()

            zos.putNextEntry(ZipEntry("../../pwned.txt"))
            zos.write("evil".toByteArray())
            zos.closeEntry()
        }

        val targetMedia = tempDir.resolve("safe-media").also { Files.createDirectories(it) }
        val service = BackupArchiveService()
        assertThrows(BackupArchiveException::class.java) {
            service.importBackup(
                inputZip = maliciousZip,
                targetMediaDir = targetMedia,
                currentConfig = QuickScreenConfig(),
                keepRoomName = true,
            )
        }
        assertFalse(Files.exists(tempDir.resolve("pwned.txt")))
    }

    @Test
    fun `default clone preserves target security and system while explicit fullRestore restores them`(@TempDir tempDir: Path) {
        val sourceMedia = tempDir.resolve("src-media").also { Files.createDirectories(it) }
        val logoBytes = byteArrayOf(0x89.toByte(), 0x50, 0x4E, 0x47, 1, 2, 3, 4)
        Files.write(sourceMedia.resolve("logo.png"), logoBytes)
        Files.write(sourceMedia.resolve("orphan-unreferenced.jpg"), byteArrayOf(1, 2, 3))

        val sourceConfig = QuickScreenConfig(
            deviceId = "qs-source",
            brand = BrandConfig(logoFile = "media/logo.png", companyName = "Template Brand"),
            room = RoomConfig(roomName = "Template Room"),
            wallpapers = WallpapersConfig(items = listOf(WallpaperItem("wp-def", "builtin://aurora-grid", "Default"))),
            security = SecurityConfig(
                diagnosticsEnabled = true,
                adminPasswordHash = "pbkdf2_sha256\$65536\$src\$hash",
                castPinEnabled = true,
                castPinMode = "static",
                castPinStatic = "9999",
                preemptionPolicy = "first_locked",
            ),
            system = SystemConfig(webPort = 8088, controlPort = 9875),
        )

        val backupZip = tempDir.resolve("template.qsbackup.zip")
        val service = BackupArchiveService()
        service.exportBackup(sourceConfig, sourceMedia, backupZip)

        val targetMedia = tempDir.resolve("dst-media").also { Files.createDirectories(it) }
        val targetConfig = QuickScreenConfig(
            deviceId = "qs-target",
            room = RoomConfig(roomName = "302 观澜会议室"),
            security = SecurityConfig(
                adminPasswordHash = "pbkdf2_sha256\$65536\$target\$secret",
                castPinEnabled = false,
                castPinStatic = "4829",
                preemptionPolicy = "last_wins",
            ),
            system = SystemConfig(webPort = 9980, controlPort = 9870),
        )

        // Default fullRestore = false -> preserves target security & system
        val cloned = service.importBackup(backupZip, targetMedia, targetConfig, keepRoomName = true)
        assertEquals("Template Brand", cloned.brand.companyName)
        assertEquals("qs-target", cloned.deviceId)
        assertEquals("302 观澜会议室", cloned.room.roomName)
        assertEquals("pbkdf2_sha256\$65536\$target\$secret", cloned.security.adminPasswordHash)
        assertFalse(cloned.security.castPinEnabled)
        assertEquals("last_wins", cloned.security.preemptionPolicy)
        assertEquals(9980, cloned.system.webPort)
        assertEquals(9870, cloned.system.controlPort)
        assertTrue(Files.exists(targetMedia.resolve("logo.png")))
        assertFalse(Files.exists(targetMedia.resolve("orphan-unreferenced.jpg")))

        // Explicit fullRestore = true -> restores security & system while keeping deviceId
        val targetMediaFull = tempDir.resolve("dst-media-full").also { Files.createDirectories(it) }
        val full = service.importBackup(backupZip, targetMediaFull, targetConfig, keepRoomName = true, fullRestore = true)
        assertEquals("qs-target", full.deviceId)
        assertEquals(false, full.security.diagnosticsEnabled)
        assertEquals("pbkdf2_sha256\$65536\$src\$hash", full.security.adminPasswordHash)
        assertTrue(full.security.castPinEnabled)
        assertEquals("9999", full.security.castPinStatic)
        assertEquals("first_locked", full.security.preemptionPolicy)
        assertEquals(8088, full.system.webPort)
    }

    @Test
    fun `rejects backup missing referenced media and enforces unpacked budget on both export and import`(@TempDir tempDir: Path) {
        val service = BackupArchiveService(maxUncompressedBytes = 2048)

        // Missing referenced media fails cleanly without modifying targetMedia
        val brokenZip = tempDir.resolve("missing-media.qsbackup.zip")
        val cfgWithMissingLogo = QuickScreenConfig(
            brand = BrandConfig(logoFile = "media/missing-logo.png"),
            wallpapers = WallpapersConfig(items = emptyList()),
        )
        ZipOutputStream(Files.newOutputStream(brokenZip)).use { zos ->
            zos.putNextEntry(ZipEntry("config.json"))
            zos.write(com.quickscreen.tv.config.QuickScreenConfigRepository.json.encodeToString(QuickScreenConfig.serializer(), cfgWithMissingLogo).toByteArray())
            zos.closeEntry()
        }
        val targetMedia = tempDir.resolve("target-media").also { Files.createDirectories(it) }
        Files.write(targetMedia.resolve("existing.png"), byteArrayOf(1, 2, 3))
        assertThrows(BackupArchiveException::class.java) {
            service.importBackup(brokenZip, targetMedia, QuickScreenConfig())
        }
        assertArrayEquals(byteArrayOf(1, 2, 3), Files.readAllBytes(targetMedia.resolve("existing.png")))

        // Export enforces unpacked budget
        val bigMedia = tempDir.resolve("big-media").also { Files.createDirectories(it) }
        Files.write(bigMedia.resolve("wp-big.jpg"), ByteArray(3000) { 0x42 })
        val bigCfg = QuickScreenConfig(
            wallpapers = WallpapersConfig(items = listOf(WallpaperItem("wp-big", "media/wp-big.jpg", "Big"))),
        )
        assertThrows(BackupArchiveException::class.java) {
            service.exportBackup(bigCfg, bigMedia, tempDir.resolve("too-big.qsbackup.zip"))
        }
    }

    @Test
    fun `validates APK magic required entries and binary AndroidManifest package metadata`(@TempDir tempDir: Path) {
        val validator = ApkUpdateValidator(expectedPackageName = "com.quickscreen.tv", minVersionCode = 2)

        val validApk = tempDir.resolve("QuickScreen-TV-v1.1.0.apk")
        Files.write(
            validApk,
            buildSyntheticApk(
                manifestPackage = "com.quickscreen.tv",
                versionCode = 2,
                includeClassesDex = true,
                includeV2SignatureBlock = true,
            ),
        )
        val validResult = validator.validate(validApk)
        assertTrue(validResult.isValid, "Expected valid APK, got error: ${validResult.error}")
        assertEquals("com.quickscreen.tv", validResult.detectedPackageName)
        assertEquals(2L, validResult.detectedVersionCode)
        assertTrue(validResult.hasV2OrV3Signature)

        // Spoofed string pool containing com.quickscreen.tv while manifest package is different MUST fail!
        val spoofedApk = tempDir.resolve("spoofed.apk")
        Files.write(
            spoofedApk,
            buildSyntheticApk(
                manifestPackage = "com.evil.spoof",
                versionCode = 5,
                extraStrings = listOf("com.quickscreen.tv"),
                includeClassesDex = true,
                includeV2SignatureBlock = true,
            ),
        )
        val spoofedResult = validator.validate(spoofedApk)
        assertFalse(spoofedResult.isValid)
        assertEquals("com.evil.spoof", spoofedResult.detectedPackageName)

        // Downgrade versionCode rejected
        val oldVerApk = tempDir.resolve("old.apk")
        Files.write(
            oldVerApk,
            buildSyntheticApk(
                manifestPackage = "com.quickscreen.tv",
                versionCode = 1,
                includeClassesDex = true,
                includeV2SignatureBlock = true,
            ),
        )
        assertFalse(validator.validate(oldVerApk).isValid)

        // Unsigned APK (missing APK Sig Block v2/v3) rejected
        val unsignedApk = tempDir.resolve("unsigned.apk")
        Files.write(
            unsignedApk,
            buildSyntheticApk(
                manifestPackage = "com.quickscreen.tv",
                versionCode = 2,
                includeClassesDex = true,
                includeV2SignatureBlock = false,
            ),
        )
        assertFalse(validator.validate(unsignedApk).isValid)

        // Non-ZIP magic rejected
        val fakeApk = tempDir.resolve("fake.apk")
        Files.writeString(fakeApk, "not a zip file")
        assertFalse(validator.validate(fakeApk).isValid)

        // ZIP missing classes.dex rejected
        val incompleteApk = tempDir.resolve("incomplete.apk")
        Files.write(
            incompleteApk,
            buildSyntheticApk(
                manifestPackage = "com.quickscreen.tv",
                versionCode = 2,
                includeClassesDex = false,
                includeV2SignatureBlock = true,
            ),
        )
        assertFalse(validator.validate(incompleteApk).isValid)
    }

    private fun buildSyntheticApk(
        manifestPackage: String,
        versionCode: Int = 2,
        extraStrings: List<String> = emptyList(),
        includeClassesDex: Boolean = true,
        includeV2SignatureBlock: Boolean = true,
    ): ByteArray {
        val out = ByteArrayOutputStream()
        ZipOutputStream(out).use { zos ->
            zos.putNextEntry(ZipEntry("AndroidManifest.xml"))
            zos.write(buildBinaryAxmlWithManifest(manifestPackage, versionCode, extraStrings))
            zos.closeEntry()

            if (includeClassesDex) {
                zos.putNextEntry(ZipEntry("classes.dex"))
                zos.write("dex\n035\u0000".toByteArray(StandardCharsets.US_ASCII))
                zos.closeEntry()
            }

            zos.putNextEntry(ZipEntry("META-INF/MANIFEST.MF"))
            zos.write("Manifest-Version: 1.0\r\n".toByteArray(StandardCharsets.US_ASCII))
            zos.closeEntry()
        }
        val zipBytes = out.toByteArray()
        return if (includeV2SignatureBlock) injectApkSigningBlockV2(zipBytes) else zipBytes
    }

    private fun buildBinaryAxmlWithManifest(
        packageName: String,
        versionCode: Int,
        extraStrings: List<String> = emptyList(),
    ): ByteArray {
        val strings = mutableListOf(
            "http://schemas.android.com/apk/res/android", // 0: android ns
            "versionCode",                                // 1: resId 0x0101021b
            "manifest",                                   // 2
            "package",                                    // 3
            packageName,                                  // 4
        )
        strings.addAll(extraStrings)

        val poolPayload = ByteArrayOutputStream()
        val offsets = IntArray(strings.size)
        for ((idx, s) in strings.withIndex()) {
            offsets[idx] = poolPayload.size()
            val utf8 = s.toByteArray(StandardCharsets.UTF_8)
            poolPayload.write(s.length)
            poolPayload.write(utf8.size)
            poolPayload.write(utf8)
            poolPayload.write(0)
        }
        while (poolPayload.size() % 4 != 0) poolPayload.write(0)
        val stringData = poolPayload.toByteArray()
        val poolHeaderSize = 28
        val stringsStart = poolHeaderSize + strings.size * 4
        val poolChunkSize = stringsStart + stringData.size

        // RES_XML_RESOURCE_MAP_TYPE (0x0180)
        val resMapIds = intArrayOf(0, 0x0101021b)
        val resMapChunkSize = 8 + resMapIds.size * 4

        // RES_XML_START_ELEMENT_TYPE (0x0102) for <manifest package="..." android:versionCode="...">
        val attrCount = 2
        val startElemHeaderSize = 16
        val startElemChunkSize = startElemHeaderSize + 20 + attrCount * 20

        val totalSize = 8 + poolChunkSize + resMapChunkSize + startElemChunkSize
        val buf = ByteBuffer.allocate(totalSize).order(ByteOrder.LITTLE_ENDIAN)

        // RES_XML_TYPE
        buf.putShort(0x0003)
        buf.putShort(0x0008)
        buf.putInt(totalSize)

        // RES_STRING_POOL_TYPE
        buf.putShort(0x0001)
        buf.putShort(poolHeaderSize.toShort())
        buf.putInt(poolChunkSize)
        buf.putInt(strings.size)
        buf.putInt(0)
        buf.putInt(1 shl 8) // UTF8_FLAG
        buf.putInt(stringsStart)
        buf.putInt(0)
        for (off in offsets) buf.putInt(off)
        buf.put(stringData)

        // RES_XML_RESOURCE_MAP_TYPE
        buf.putShort(0x0180)
        buf.putShort(0x0008)
        buf.putInt(resMapChunkSize)
        for (id in resMapIds) buf.putInt(id)

        // RES_XML_START_ELEMENT_TYPE
        buf.putShort(0x0102)
        buf.putShort(startElemHeaderSize.toShort())
        buf.putInt(startElemChunkSize)
        buf.putInt(1)  // lineNumber
        buf.putInt(-1) // comment
        buf.putInt(-1) // ns
        buf.putInt(2)  // name ("manifest")
        buf.putShort(20) // attributeStart
        buf.putShort(20) // attributeSize
        buf.putShort(attrCount.toShort())
        buf.putShort(0) // idIndex
        buf.putShort(0) // classIndex
        buf.putShort(0) // styleIndex

        // Attr 0: package="<packageName>"
        buf.putInt(-1) // ns
        buf.putInt(3)  // name ("package")
        buf.putInt(4)  // rawValue
        buf.putShort(8)
        buf.put(0)
        buf.put(0x03)  // TYPE_STRING
        buf.putInt(4)

        // Attr 1: android:versionCode=<versionCode>
        buf.putInt(0)  // ns ("http://schemas.android.com/apk/res/android")
        buf.putInt(1)  // name ("versionCode")
        buf.putInt(-1) // rawValue
        buf.putShort(8)
        buf.put(0)
        buf.put(0x10)  // TYPE_INT_DEC
        buf.putInt(versionCode)

        return buf.array()
    }

    private fun injectApkSigningBlockV2(zipBytes: ByteArray): ByteArray {
        val eocdOffset = findEocdOffset(zipBytes)
        val buf = ByteBuffer.wrap(zipBytes).order(ByteOrder.LITTLE_ENDIAN)
        val cdOffset = buf.getInt(eocdOffset + 16)

        val v2Payload = byteArrayOf(0x01, 0x02, 0x03, 0x04)
        val pairLen = 4L + v2Payload.size.toLong()
        val pairsSize = 8 + 4 + v2Payload.size
        // APK Signing Block = sizeOfBlock(8) + pairs + sizeOfBlock(8) + magic(16)
        val sizeOfBlock = pairsSize.toLong() + 8L + 16L
        val totalBlockSize = 8 + sizeOfBlock.toInt()
        val sigBlock = ByteBuffer.allocate(totalBlockSize).order(ByteOrder.LITTLE_ENDIAN)
        sigBlock.putLong(sizeOfBlock)
        sigBlock.putLong(pairLen)
        sigBlock.putInt(0x7109871a) // APK Signature Scheme v2 ID
        sigBlock.put(v2Payload)
        sigBlock.putLong(sizeOfBlock)
        sigBlock.put("APK Sig Block 42".toByteArray(StandardCharsets.US_ASCII))

        val out = ByteArray(zipBytes.size + totalBlockSize)
        System.arraycopy(zipBytes, 0, out, 0, cdOffset)
        System.arraycopy(sigBlock.array(), 0, out, cdOffset, totalBlockSize)
        System.arraycopy(zipBytes, cdOffset, out, cdOffset + totalBlockSize, zipBytes.size - cdOffset)

        // Patch EOCD cdOffset field
        val patchedEocdOffset = eocdOffset + totalBlockSize
        val outBuf = ByteBuffer.wrap(out).order(ByteOrder.LITTLE_ENDIAN)
        outBuf.putInt(patchedEocdOffset + 16, cdOffset + totalBlockSize)
        return out
    }

    private fun findEocdOffset(bytes: ByteArray): Int {
        for (i in bytes.size - 22 downTo maxOf(0, bytes.size - 65557)) {
            if (
                bytes[i] == 0x50.toByte() &&
                bytes[i + 1] == 0x4B.toByte() &&
                bytes[i + 2] == 0x05.toByte() &&
                bytes[i + 3] == 0x06.toByte()
            ) {
                return i
            }
        }
        error("EOCD not found")
    }
}
