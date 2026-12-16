package com.quickscreen.tv.backup

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.io.TempDir
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.charset.StandardCharsets
import java.nio.file.Files
import java.nio.file.Path
import java.security.MessageDigest
import java.util.Locale
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

class ApkUpdateValidatorTest {

    @Test
    fun `extracts v2 and v3 signer certificate SHA-256 and enforces installed version and signer rules`(@TempDir tempDir: Path) {
        val certA = "SYNTHETIC-X509-DER-CERT-RELEASE-KEY-A".toByteArray(StandardCharsets.UTF_8)
        val certB = "SYNTHETIC-X509-DER-CERT-OTHER-KEY-B".toByteArray(StandardCharsets.UTF_8)
        val certASha256 = sha256Hex(certA)
        val certBSha256 = sha256Hex(certB)

        val validator = ApkUpdateValidator(
            expectedPackageName = "com.quickscreen.tv",
            installedVersionCode = 100L,
            allowSameVersion = false,
            expectedSignerCertSha256 = setOf(certASha256.uppercase(Locale.ROOT)),
        )

        // 1. Same signer + higher versionCode (v2 block) -> accepted
        val upgradeApk = tempDir.resolve("upgrade-101.apk")
        Files.write(
            upgradeApk,
            buildSignedSyntheticApk(
                packageName = "com.quickscreen.tv",
                versionCode = 101,
                schemeBlockId = 0x7109871a, // v2
                signerCertDer = certA,
            ),
        )
        val upgradeRes = validator.validate(upgradeApk)
        assertTrue(upgradeRes.isValid, "Expected valid upgrade, got ${upgradeRes.error}")
        assertEquals(101L, upgradeRes.detectedVersionCode)
        assertEquals(listOf(certASha256), upgradeRes.detectedSignerCertSha256)
        assertNull(upgradeRes.errorCode)

        // 2. Same signer + higher versionCode (v3 block) -> accepted
        val upgradeV3Apk = tempDir.resolve("upgrade-102-v3.apk")
        Files.write(
            upgradeV3Apk,
            buildSignedSyntheticApk(
                packageName = "com.quickscreen.tv",
                versionCode = 102,
                schemeBlockId = -0x0fac9740, // 0xf05368c0 v3
                signerCertDer = certA,
            ),
        )
        val upgradeV3Res = validator.validate(upgradeV3Apk)
        assertTrue(upgradeV3Res.isValid, "Expected valid v3 upgrade, got ${upgradeV3Res.error}")
        assertEquals(listOf(certASha256), upgradeV3Res.detectedSignerCertSha256)

        // 3. Downgrade versionCode (99 < 100) -> VERSION_DOWNGRADE
        val downgradeApk = tempDir.resolve("downgrade-99.apk")
        Files.write(
            downgradeApk,
            buildSignedSyntheticApk(
                packageName = "com.quickscreen.tv",
                versionCode = 99,
                schemeBlockId = 0x7109871a,
                signerCertDer = certA,
            ),
        )
        val downgradeRes = validator.validate(downgradeApk)
        assertFalse(downgradeRes.isValid)
        assertEquals("VERSION_DOWNGRADE", downgradeRes.errorCode)

        // 4. Same versionCode (100 == 100) with allowSameVersion = false -> VERSION_SAME
        val sameVerApk = tempDir.resolve("same-100.apk")
        Files.write(
            sameVerApk,
            buildSignedSyntheticApk(
                packageName = "com.quickscreen.tv",
                versionCode = 100,
                schemeBlockId = 0x7109871a,
                signerCertDer = certA,
            ),
        )
        val sameRes = validator.validate(sameVerApk)
        assertFalse(sameRes.isValid)
        assertEquals("VERSION_SAME", sameRes.errorCode)

        // 4b. Same versionCode allowed when allowSameVersion = true
        val sameAllowedValidator = ApkUpdateValidator(
            expectedPackageName = "com.quickscreen.tv",
            installedVersionCode = 100L,
            allowSameVersion = true,
            expectedSignerCertSha256 = setOf(certASha256),
        )
        assertTrue(sameAllowedValidator.validate(sameVerApk).isValid)

        // 5. Different signer certificate -> SIGNATURE_MISMATCH
        val wrongSignerApk = tempDir.resolve("wrong-signer-105.apk")
        Files.write(
            wrongSignerApk,
            buildSignedSyntheticApk(
                packageName = "com.quickscreen.tv",
                versionCode = 105,
                schemeBlockId = 0x7109871a,
                signerCertDer = certB,
            ),
        )
        val mismatchRes = validator.validate(wrongSignerApk)
        assertFalse(mismatchRes.isValid)
        assertEquals("SIGNATURE_MISMATCH", mismatchRes.errorCode)
        assertEquals(listOf(certBSha256), mismatchRes.detectedSignerCertSha256)

        // 6. Unsigned APK -> SIGNATURE_MISSING
        val unsignedApk = tempDir.resolve("unsigned-105.apk")
        Files.write(
            unsignedApk,
            buildSignedSyntheticApk(
                packageName = "com.quickscreen.tv",
                versionCode = 105,
                schemeBlockId = null,
                signerCertDer = null,
            ),
        )
        val unsignedRes = validator.validate(unsignedApk)
        assertFalse(unsignedRes.isValid)
        assertEquals("SIGNATURE_MISSING", unsignedRes.errorCode)
    }

    private fun buildSignedSyntheticApk(
        packageName: String,
        versionCode: Int,
        schemeBlockId: Int?,
        signerCertDer: ByteArray?,
    ): ByteArray {
        val out = ByteArrayOutputStream()
        ZipOutputStream(out).use { zos ->
            zos.putNextEntry(ZipEntry("AndroidManifest.xml"))
            zos.write(buildBinaryAxml(packageName, versionCode))
            zos.closeEntry()

            zos.putNextEntry(ZipEntry("classes.dex"))
            zos.write("dex\n035\u0000".toByteArray(StandardCharsets.US_ASCII))
            zos.closeEntry()
        }
        val zipBytes = out.toByteArray()
        if (schemeBlockId == null || signerCertDer == null) return zipBytes

        val payload = buildV2OrV3SignerPayload(signerCertDer, isV3 = (schemeBlockId != 0x7109871a))
        return injectApkSigningBlock(zipBytes, schemeBlockId, payload)
    }

    private fun buildV2OrV3SignerPayload(certDer: ByteArray, isV3: Boolean): ByteArray {
        fun lp(bytes: ByteArray): ByteArray {
            val b = ByteBuffer.allocate(4 + bytes.size).order(ByteOrder.LITTLE_ENDIAN)
            b.putInt(bytes.size)
            b.put(bytes)
            return b.array()
        }

        val digests = lp(ByteArray(0))
        val certs = lp(lp(certDer))
        val signedDataBody = ByteArrayOutputStream().apply {
            write(digests)
            write(certs)
            if (isV3) {
                val sdkBuf = ByteBuffer.allocate(8).order(ByteOrder.LITTLE_ENDIAN)
                sdkBuf.putInt(26)
                sdkBuf.putInt(Int.MAX_VALUE)
                write(sdkBuf.array())
            }
            write(lp(ByteArray(0))) // additional_attributes
        }.toByteArray()

        val signerBody = ByteArrayOutputStream().apply {
            write(lp(signedDataBody))
            if (isV3) {
                val sdkBuf = ByteBuffer.allocate(8).order(ByteOrder.LITTLE_ENDIAN)
                sdkBuf.putInt(26)
                sdkBuf.putInt(Int.MAX_VALUE)
                write(sdkBuf.array())
            }
            write(lp(ByteArray(0))) // signatures
            write(lp(ByteArray(0))) // public_key
        }.toByteArray()

        return lp(lp(signerBody))
    }

    private fun injectApkSigningBlock(zipBytes: ByteArray, blockId: Int, valuePayload: ByteArray): ByteArray {
        var eocdOffset = -1
        for (i in zipBytes.size - 22 downTo maxOf(0, zipBytes.size - 65557)) {
            if (
                zipBytes[i] == 0x50.toByte() &&
                zipBytes[i + 1] == 0x4B.toByte() &&
                zipBytes[i + 2] == 0x05.toByte() &&
                zipBytes[i + 3] == 0x06.toByte()
            ) {
                eocdOffset = i
                break
            }
        }
        require(eocdOffset >= 0) { "EOCD not found" }

        val buf = ByteBuffer.wrap(zipBytes).order(ByteOrder.LITTLE_ENDIAN)
        val cdOffset = buf.getInt(eocdOffset + 16)

        val pairLen = 4L + valuePayload.size.toLong()
        val pairsSize = 8 + 4 + valuePayload.size
        val sizeOfBlock = pairsSize.toLong() + 8L + 16L
        val totalBlockSize = 8 + sizeOfBlock.toInt()
        val sigBlock = ByteBuffer.allocate(totalBlockSize).order(ByteOrder.LITTLE_ENDIAN)
        sigBlock.putLong(sizeOfBlock)
        sigBlock.putLong(pairLen)
        sigBlock.putInt(blockId)
        sigBlock.put(valuePayload)
        sigBlock.putLong(sizeOfBlock)
        sigBlock.put("APK Sig Block 42".toByteArray(StandardCharsets.US_ASCII))

        val out = ByteArray(zipBytes.size + totalBlockSize)
        System.arraycopy(zipBytes, 0, out, 0, cdOffset)
        System.arraycopy(sigBlock.array(), 0, out, cdOffset, totalBlockSize)
        System.arraycopy(zipBytes, cdOffset, out, cdOffset + totalBlockSize, zipBytes.size - cdOffset)

        val patchedEocdOffset = eocdOffset + totalBlockSize
        ByteBuffer.wrap(out).order(ByteOrder.LITTLE_ENDIAN).putInt(patchedEocdOffset + 16, cdOffset + totalBlockSize)
        return out
    }

    private fun buildBinaryAxml(packageName: String, versionCode: Int): ByteArray {
        val strings = listOf(
            "http://schemas.android.com/apk/res/android",
            "versionCode",
            "manifest",
            "package",
            packageName,
        )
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
        val headerSize = 28
        val stringsStart = headerSize + strings.size * 4
        val poolChunkSize = stringsStart + stringData.size
        val resMapIds = intArrayOf(0, 0x0101021b)
        val resMapChunkSize = 8 + resMapIds.size * 4
        val startElemChunkSize = 16 + 20 + 2 * 20
        val totalSize = 8 + poolChunkSize + resMapChunkSize + startElemChunkSize

        val buf = ByteBuffer.allocate(totalSize).order(ByteOrder.LITTLE_ENDIAN)
        buf.putShort(0x0003)
        buf.putShort(0x0008)
        buf.putInt(totalSize)
        buf.putShort(0x0001)
        buf.putShort(headerSize.toShort())
        buf.putInt(poolChunkSize)
        buf.putInt(strings.size)
        buf.putInt(0)
        buf.putInt(1 shl 8)
        buf.putInt(stringsStart)
        buf.putInt(0)
        for (off in offsets) buf.putInt(off)
        buf.put(stringData)

        buf.putShort(0x0180)
        buf.putShort(0x0008)
        buf.putInt(resMapChunkSize)
        for (id in resMapIds) buf.putInt(id)

        buf.putShort(0x0102)
        buf.putShort(16)
        buf.putInt(startElemChunkSize)
        buf.putInt(1)
        buf.putInt(-1)
        buf.putInt(-1)
        buf.putInt(2)
        buf.putShort(20)
        buf.putShort(20)
        buf.putShort(2)
        buf.putShort(0)
        buf.putShort(0)
        buf.putShort(0)
        buf.putInt(-1)
        buf.putInt(3)
        buf.putInt(4)
        buf.putShort(8)
        buf.put(0)
        buf.put(0x03)
        buf.putInt(4)
        buf.putInt(0)
        buf.putInt(1)
        buf.putInt(-1)
        buf.putShort(8)
        buf.put(0)
        buf.put(0x10)
        buf.putInt(versionCode)
        return buf.array()
    }

    private fun sha256Hex(bytes: ByteArray): String {
        val digest = MessageDigest.getInstance("SHA-256").digest(bytes)
        return digest.joinToString("") { String.format(Locale.ROOT, "%02x", it.toInt() and 0xFF) }
    }
}
