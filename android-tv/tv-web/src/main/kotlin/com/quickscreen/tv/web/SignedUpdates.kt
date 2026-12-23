package com.quickscreen.tv.web

import java.io.ByteArrayOutputStream
import java.io.File
import java.io.OutputStream
import java.net.HttpURLConnection
import java.net.URI
import java.security.KeyFactory
import java.security.MessageDigest
import java.security.Signature
import java.security.spec.X509EncodedKeySpec
import kotlin.io.encoding.Base64
import kotlin.io.encoding.ExperimentalEncodingApi
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

private const val FEED = "https://github.com/dannyzhu/QuickScreen/releases/latest/download/updates.json"
private const val PUBLIC_KEY = "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEI8Zzl0fHllkSyr7RBDINKGsNwnuFerGQPptNHfqyijpnld6YaCzVe63eji6GykMBpbSiYC8vYl8MC+bYbnh2+Q=="

private suspend fun fetch(url: String, limit: Long, output: OutputStream) {
    val uri = URI(url)
    require(uri.scheme == "https" && !uri.host.isNullOrBlank())
    val connection = uri.toURL().openConnection() as HttpURLConnection
    try {
        connection.connectTimeout = 10000
        connection.readTimeout = 15000
        connection.setRequestProperty("Accept-Encoding", "identity")
        require(connection.responseCode == 200 && connection.url.protocol == "https")
        connection.inputStream.use { input ->
            var total = 0L
            val buffer = ByteArray(32768)
            while (true) {
                currentCoroutineContext().ensureActive()
                val count = input.read(buffer)
                if (count < 0) break
                total += count
                require(total <= limit)
                output.write(buffer, 0, count)
            }
        }
    } finally { connection.disconnect() }
}

@Serializable
private data class Catalog(val schema: Int, val packages: Map<String, TvPackage>)

@Serializable
data class TvPackage(val version: String, val size: Long, val sha256: String, val url: String) {
    companion object {
        @OptIn(ExperimentalEncodingApi::class)
        internal fun parse(text: String, key: String = PUBLIC_KEY): TvPackage {
            val envelope = Json.decodeFromString<Map<String, String>>(text)
            val payload = envelope.getValue("payload")
            val verifier = Signature.getInstance("SHA256withECDSA")
            verifier.initVerify(KeyFactory.getInstance("EC").generatePublic(X509EncodedKeySpec(Base64.decode(key))))
            verifier.update(payload.toByteArray())
            require(verifier.verify(Base64.decode(envelope.getValue("signature"))))
            val manifest = Json.decodeFromString<Catalog>(payload)
            require(manifest.schema == 1)
            return manifest.packages.getValue("tv").also {
                val uri = URI(it.url)
                require(uri.scheme == "https" && !uri.host.isNullOrBlank() && uri.path.endsWith(".apk"))
                require(it.size in 1..150L * 1024 * 1024 && it.sha256.matches(Regex("[0-9a-f]{64}")))
            }
        }

        suspend fun latest(): TvPackage = withContext(Dispatchers.IO) {
            val output = ByteArrayOutputStream()
            fetch(FEED, 65536, output)
            parse(output.toString("UTF-8"))
        }
    }

    fun newerThan(current: String): Boolean {
        fun code(value: String): Long {
            val parts = value.split(".")
            require(parts.size == 3)
            return parts.fold(0L) { sum, part ->
                val n = part.toInt()
                require(n in 0..999999 && n.toString() == part)
                sum * 1000000 + n
            }
        }
        return code(version) > code(current)
    }

    fun matches(file: File): Boolean {
        if (!file.isFile || file.length() != size) return false
        val digest = MessageDigest.getInstance("SHA-256")
        file.inputStream().use { input ->
            val buffer = ByteArray(32768)
            while (true) {
                val n = input.read(buffer)
                if (n < 0) break
                digest.update(buffer, 0, n)
            }
        }
        return digest.digest().joinToString("") { "%02x".format(it) } == sha256
    }

    suspend fun download(directory: File): File = withContext(Dispatchers.IO) {
        directory.mkdirs()
        val apk = File(directory, "QuickScreen.apk")
        if (!matches(apk)) {
            val temp = File.createTempFile("download-", ".part", directory)
            try {
                temp.outputStream().use { fetch(url, size, it) }
                require(matches(temp) && temp.renameTo(apk))
            } finally { temp.delete() }
        }
        apk
    }
}

class SignedUpdateChecker(private val current: String) : UpdateChecker {
    override suspend fun check(): UpdateCheckResponse = try {
        val item = TvPackage.latest()
        UpdateCheckResponse(current, item.version, item.newerThan(current.removeSuffix("-debug")), releaseUrl = item.url)
    } catch (e: CancellationException) {
        throw e
    } catch (_: Exception) {
        UpdateCheckResponse(currentVersion = current, offline = true)
    }
}
