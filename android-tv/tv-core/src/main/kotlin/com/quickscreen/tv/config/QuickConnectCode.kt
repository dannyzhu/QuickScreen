package com.quickscreen.tv.config

import java.net.Inet4Address
import java.net.InetAddress

const val DEFAULT_CONTROL_PORT = 9870
const val DEFAULT_MEDIA_PORT = 9871
const val DEFAULT_WEB_PORT = 9980

data class ConnectTarget(
    val host: String,
    val port: Int,
)

class QuickConnectCodeException(message: String) : IllegalArgumentException(message)

object QuickConnectCode {
    private const val ALPHABET = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"

    fun encode(ipv4: String, port: Int = DEFAULT_CONTROL_PORT): String {
        val octets = parseIpv4Octets(ipv4)
            ?: throw QuickConnectCodeException("Invalid IPv4 address: $ipv4")
        val o0 = octets[0]
        val o1 = octets[1]
        val o2 = octets[2]
        val o3 = octets[3]

        val payload26: Int = when {
            o0 == 192 && o1 == 168 -> {
                if (port < DEFAULT_CONTROL_PORT || port > DEFAULT_CONTROL_PORT + 255) {
                    throw QuickConnectCodeException("Port $port cannot be encoded for 192.168.x.y")
                }
                val portOffset = (port - DEFAULT_CONTROL_PORT) and 0xFF
                (portOffset shl 16) or (o2 shl 8) or o3
            }

            o0 == 10 -> {
                if (port != DEFAULT_CONTROL_PORT) {
                    throw QuickConnectCodeException("Port $port cannot be encoded for 10.x.y.z")
                }
                (1 shl 24) or (o1 shl 16) or (o2 shl 8) or o3
            }

            o0 == 172 && o1 in 16..31 -> {
                if (port != DEFAULT_CONTROL_PORT) {
                    throw QuickConnectCodeException("Port $port cannot be encoded for 172.16-31.x.y")
                }
                val x = (o1 - 16) and 0xF
                (2 shl 24) or (x shl 16) or (o2 shl 8) or o3
            }

            else -> throw QuickConnectCodeException("IPv4 address $ipv4 is not in a supported private LAN subnet")
        }

        val val30 = (payload26 shl 4) or checksum4(payload26)
        val chars = CharArray(6) { idx ->
            val shift = 25 - (idx * 5)
            ALPHABET[(val30 ushr shift) and 0x1F]
        }
        return "${chars[0]}${chars[1]}${chars[2]}-${chars[3]}${chars[4]}${chars[5]}"
    }

    fun decode(code: String): ConnectTarget {
        val cleaned = code.filter { !it.isWhitespace() && it != '-' }
        if (cleaned.length != 6) {
            throw QuickConnectCodeException("Invalid quick-connect code length: $code")
        }

        var val30 = 0
        for (ch in cleaned) {
            val30 = (val30 shl 5) or crockfordValue(ch)
        }

        val payload26 = val30 ushr 4
        val csum = val30 and 0xF
        if (csum != checksum4(payload26)) {
            throw QuickConnectCodeException("Quick-connect code checksum mismatch: $code")
        }

        return when (val subnetType = (payload26 ushr 24) and 0x3) {
            0 -> {
                val portOffset = (payload26 ushr 16) and 0xFF
                val a = (payload26 ushr 8) and 0xFF
                val b = payload26 and 0xFF
                ConnectTarget("192.168.$a.$b", DEFAULT_CONTROL_PORT + portOffset)
            }

            1 -> {
                val a = (payload26 ushr 16) and 0xFF
                val b = (payload26 ushr 8) and 0xFF
                val c = payload26 and 0xFF
                ConnectTarget("10.$a.$b.$c", DEFAULT_CONTROL_PORT)
            }

            2 -> {
                val x = (payload26 ushr 16) and 0xF
                val a = (payload26 ushr 8) and 0xFF
                val b = payload26 and 0xFF
                ConnectTarget("172.${16 + x}.$a.$b", DEFAULT_CONTROL_PORT)
            }

            else -> throw QuickConnectCodeException("Reserved subnet type $subnetType in code: $code")
        }
    }

    fun parseTarget(input: String): ConnectTarget {
        val trimmed = input.trim()
        if (trimmed.isEmpty()) {
            throw QuickConnectCodeException("Empty connect target")
        }

        val colonIdx = trimmed.lastIndexOf(':')
        if (colonIdx > 0 && trimmed.indexOf(':') == colonIdx) {
            val hostPart = trimmed.substring(0, colonIdx)
            val portPart = trimmed.substring(colonIdx + 1).toIntOrNull()
            if (parseIpv4Octets(hostPart) != null && portPart != null && portPart in 1..65535) {
                return ConnectTarget(hostPart, portPart)
            }
        }

        if (parseIpv4Octets(trimmed) != null) {
            return ConnectTarget(trimmed, DEFAULT_CONTROL_PORT)
        }

        return decode(trimmed)
    }

    fun encodeOrNull(ipv4: String, port: Int = DEFAULT_CONTROL_PORT): String? =
        runCatching { encode(ipv4, port) }.getOrNull()

    private fun checksum4(payload26: Int): Int {
        var acc = 0
        var shift = 0
        while (shift <= 24) {
            acc = acc xor ((payload26 ushr shift) and 0xF)
            shift += 4
        }
        return acc and 0xF
    }

    private fun crockfordValue(ch: Char): Int {
        val normalized = when (ch.uppercaseChar()) {
            'O' -> '0'
            'I', 'L' -> '1'
            else -> ch.uppercaseChar()
        }
        val idx = ALPHABET.indexOf(normalized)
        if (idx < 0) {
            throw QuickConnectCodeException("Invalid Crockford Base32 character: '$ch'")
        }
        return idx
    }

    private fun parseIpv4Octets(ip: String): IntArray? {
        val parts = ip.split('.')
        if (parts.size != 4) return null
        val octets = IntArray(4)
        for (i in 0..3) {
            val part = parts[i]
            if (part.isEmpty() || part.length > 3 || !part.all { it.isDigit() }) return null
            val v = part.toIntOrNull() ?: return null
            if (v !in 0..255) return null
            octets[i] = v
        }
        // Double-check validity via InetAddress without DNS resolution
        val bytes = ByteArray(4) { octets[it].toByte() }
        if (InetAddress.getByAddress(bytes) !is Inet4Address) return null
        return octets
    }
}
