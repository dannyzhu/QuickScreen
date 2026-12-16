package com.quickscreen.tv.coordinator

import java.nio.charset.StandardCharsets
import java.security.MessageDigest
import java.security.SecureRandom
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

object PinAuth {
    private val random = SecureRandom()

    fun isValidPin(pin: String): Boolean =
        pin.length == 4 && pin.all { it in '0'..'9' }

    fun computeHmac(nonce: String, pin: String): String {
        require(isValidPin(pin)) { "PIN must be exactly 4 ASCII digits" }
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(nonce.toByteArray(StandardCharsets.UTF_8), "HmacSHA256"))
        val raw = mac.doFinal(pin.toByteArray(StandardCharsets.UTF_8))
        return raw.joinToString("") { "%02x".format(it) }
    }

    fun verifyHmac(nonce: String, expectedPin: String, providedHmacHex: String): Boolean {
        if (!isValidPin(expectedPin)) return false
        val providedBytes = hexToBytes(providedHmacHex.trim()) ?: return false
        if (providedBytes.size != 32) return false
        val expectedBytes = hexToBytes(computeHmac(nonce, expectedPin)) ?: return false
        return MessageDigest.isEqual(expectedBytes, providedBytes)
    }

    fun generateNonce(): String {
        val bytes = ByteArray(16)
        random.nextBytes(bytes)
        return bytes.joinToString("") { "%02x".format(it) }
    }

    fun generateDynamicPin(): String = "%04d".format(random.nextInt(10_000))

    fun generateToken(prefix: String): String {
        val bytes = ByteArray(16)
        random.nextBytes(bytes)
        return "${prefix}_${bytes.joinToString("") { "%02x".format(it) }}"
    }

    private fun hexToBytes(hex: String): ByteArray? {
        if (hex.length % 2 != 0) return null
        val out = ByteArray(hex.length / 2)
        for (i in out.indices) {
            val hi = hex[i * 2].digitToIntOrNull(16) ?: return null
            val lo = hex[i * 2 + 1].digitToIntOrNull(16) ?: return null
            out[i] = ((hi shl 4) or lo).toByte()
        }
        return out
    }
}
