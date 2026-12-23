package com.quickscreen.tv.web

import java.io.File
import kotlinx.serialization.json.Json
import org.junit.jupiter.api.Test
import kotlin.test.*

class SignedUpdateTest {
    @Test fun packagedRelease() {
        val root = System.getenv("QS_TEST_UPDATE_DIRECTORY")
        org.junit.jupiter.api.Assumptions.assumeTrue(root != null)
        val item = TvPackage.parse(File(root, "updates.json").readText())
        val apk = File(root, item.url.substringAfterLast('/'))
        assertTrue(item.matches(apk))
        val validator = com.quickscreen.tv.backup.ApkUpdateValidator(installedVersionCode = 1)
        val result = validator.validate(apk.toPath())
        assertTrue(result.isValid, result.error)
        assertTrue(result.detectedSignerCertSha256.isNotEmpty())
        assertFalse(com.quickscreen.tv.backup.ApkUpdateValidator(
            installedVersionCode = result.detectedVersionCode,
        ).validate(apk.toPath()).isValid)
        assertFalse(com.quickscreen.tv.backup.ApkUpdateValidator(
            expectedSignerCertSha256 = setOf("0".repeat(64)),
        ).validate(apk.toPath()).isValid)
    }

    @Test fun signedReleaseSelection() {
        val fixture = File("../../scripts/fixtures/update-test.json").readText()
        val key = Json.decodeFromString<Map<String,String>>(fixture).getValue("publicKey")
        assertFails { TvPackage.parse(fixture) }
        assertFails { TvPackage.parse(fixture.replace("1.1.78", "2.0.0"), key) }
        val item = TvPackage.parse(fixture, key)
        assertEquals("1.1.78", item.version)
        assertTrue(item.newerThan("1.1.9"))
        assertFalse(item.newerThan("1.1.78"))
        assertFalse(item.newerThan("1.10.1"))
        assertFails { item.newerThan("1.2") }
        val file = File.createTempFile("update", ".apk")
        try {
            file.writeText("abc")
            assertTrue(item.matches(file))
            file.writeText("abd")
            assertFalse(item.matches(file))
            file.writeText("abcx")
            assertFalse(item.matches(file))
        } finally { file.delete() }
    }
}
