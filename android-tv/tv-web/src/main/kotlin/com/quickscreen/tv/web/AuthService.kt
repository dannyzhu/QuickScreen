package com.quickscreen.tv.web

import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Base64
import java.util.concurrent.ConcurrentHashMap
import javax.crypto.SecretKeyFactory
import javax.crypto.spec.PBEKeySpec

class AuthService(
    private val tokenTtlMillis: Long = 24L * 60L * 60L * 1000L,
    private val clockMillis: () -> Long = System::currentTimeMillis,
) {
    private val random = SecureRandom()
    private val sessions = ConcurrentHashMap<String, Long>()

    fun hashPassword(password: String): String {
        val salt = ByteArray(16)
        random.nextBytes(salt)
        val derived = deriveKey(password, salt)
        val saltB64 = Base64.getEncoder().encodeToString(salt)
        val hashB64 = Base64.getEncoder().encodeToString(derived)
        return "pbkdf2_sha256$65536$$saltB64$$hashB64"
    }

    fun verifyPassword(password: String, storedHash: String?): Boolean {
        if (storedHash.isNullOrBlank()) return false
        val parts = storedHash.split('$')
        if (parts.size != 4 || parts[0] != "pbkdf2_sha256") return false
        val iterations = parts[1].toIntOrNull() ?: return false
        val salt = runCatching { Base64.getDecoder().decode(parts[2]) }.getOrNull() ?: return false
        val expected = runCatching { Base64.getDecoder().decode(parts[3]) }.getOrNull() ?: return false
        val actual = deriveKey(password, salt, iterations)
        return MessageDigest.isEqual(expected, actual)
    }

    fun issueToken(): LoginResponse {
        val raw = ByteArray(32)
        random.nextBytes(raw)
        val token = Base64.getUrlEncoder().withoutPadding().encodeToString(raw)
        sessions[token] = clockMillis() + tokenTtlMillis
        return LoginResponse(token = token, expiresInSec = tokenTtlMillis / 1000L)
    }

    fun isValidToken(token: String?): Boolean {
        if (token.isNullOrBlank()) return false
        val expiresAt = sessions[token] ?: return false
        if (clockMillis() > expiresAt) {
            sessions.remove(token)
            return false
        }
        return true
    }

    fun revokeAllTokens() {
        sessions.clear()
    }

    private fun deriveKey(password: String, salt: ByteArray, iterations: Int = 65536): ByteArray {
        val spec = PBEKeySpec(password.toCharArray(), salt, iterations, 256)
        return SecretKeyFactory.getInstance("PBKDF2WithHmacSHA256").generateSecret(spec).encoded
    }
}
