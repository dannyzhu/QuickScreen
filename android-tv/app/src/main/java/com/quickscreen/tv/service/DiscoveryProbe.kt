package com.quickscreen.tv.service

import java.io.IOException
import java.net.DatagramPacket
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.MulticastSocket
import java.net.NetworkInterface
import java.net.SocketTimeoutException

internal data class DiscoveryEndpoint(val name: String, val port: Int)

/** Legacy unicast replies to multicast PTR questions. Never compete with NSD for UDP 5353. */
internal object DiscoveryProbe {
    private fun labels(service: DiscoveryService) = service.type.split('.').dropLast(1) + "local"

    fun question(service: DiscoveryService): ByteArray {
        var bytes = ByteArray(12).apply { this[5] = 1 }
        for (label in labels(service)) bytes += byteArrayOf(label.length.toByte()) + label.toByteArray()
        return bytes + byteArrayOf(0, 0, 12, 0, 1)
    }

    // Accumulate only this probe's answers. A PTR may arrive before its SRV,
    // TXT and host address, and additional records can be in separate packets.
    internal class Replies(private val address: ByteArray) {
        private val instances = mutableSetOf<List<String>>()
        private val targets = mutableMapOf<List<String>, Pair<Int, List<String>>>()
        private val txt = mutableSetOf<List<String>>()
        private val local = mutableSetOf<List<String>>()

        private fun key(type: DiscoveryService, name: String) = listOf(name.lowercase()) + labels(type)

        fun seen(type: DiscoveryService, name: String) = key(type, name) in instances

        fun resolved(expected: Map<DiscoveryService, DiscoveryEndpoint>) = expected.filter { (type, endpoint) ->
            val instance = key(type, endpoint.name)
            val target = targets[instance]
            instance in instances && instance in txt && target != null &&
                target.first == endpoint.port && target.second in local
        }.keys

        fun add(packet: ByteArray) {
            try {
                val reader = DnsReader(packet)
                reader.u16()
                if (reader.u16() and 0xfa0f != 0x8000) return
                val questions = reader.u16()
                val answers = reader.u16()
                val authority = reader.u16()
                val count = answers + authority + reader.u16()
                if (questions > 32 || count > 128) return
                repeat(questions) {
                    reader.name()
                    reader.pos += 4
                }
                repeat(count) { index ->
                    val owner = reader.name()
                    val type = reader.u16()
                    val internet = reader.u16() and 0x7fff == 1
                    val live = (reader.u16() or reader.u16()) != 0
                    val size = reader.u16()
                    val end = reader.pos + size
                    if (end > packet.size) return
                    if (internet && live && index !in answers until answers + authority) {
                        when {
                            type == 12 && index < answers -> {
                                val target = reader.name()
                                if (reader.pos == end && target.drop(1) == owner) instances.add(target)
                            }
                            type == 33 && size >= 7 -> {
                                reader.pos += 4
                                val port = reader.u16()
                                val host = reader.name()
                                if (reader.pos == end && port > 0 && host.isNotEmpty()) targets[owner] = port to host
                            }
                            type == 16 && size > 1 -> {
                                while (reader.pos < end) {
                                    val length = reader.byte()
                                    reader.pos += length
                                }
                                if (reader.pos == end) txt.add(owner)
                            }
                            type == 1 && size == 4 && address.contentEquals(packet.copyOfRange(reader.pos, end)) ->
                                local.add(owner)
                        }
                    }
                    reader.pos = end
                }
            } catch (_: IllegalArgumentException) {
                // An invalid label or pointer ends this packet, not the probe.
            }
        }
    }

    fun answers(packet: ByteArray, service: DiscoveryService, instance: String): Boolean =
        Replies(byteArrayOf()).apply { add(packet) }.seen(service, instance)

    private class DnsReader(private val bytes: ByteArray) {
        var pos = 0
        fun byte(): Int {
            require(pos < bytes.size)
            return bytes[pos++].toInt() and 255
        }
        fun u16() = (byte() shl 8) or byte()

        fun name(): List<String> {
            val parts = mutableListOf<String>()
            var resume = -1
            var length = 0
            repeat(128) {
                val n = byte()
                when {
                    n == 0 -> {
                        if (resume >= 0) pos = resume
                        return parts
                    }
                    n >= 192 -> {
                        val offset = ((n and 63) shl 8) or byte()
                        require(offset in 12 until pos - 2)
                        if (resume < 0) resume = pos
                        pos = offset
                    }
                    else -> {
                        length += n + 1
                        require(n <= 63 && length < 255 && pos + n <= bytes.size)
                        parts += String(bytes, pos, n, Charsets.UTF_8).lowercase()
                        pos += n
                    }
                }
            }
            throw IllegalArgumentException("Invalid DNS name")
        }
    }

    /** Only local responses count. A successful loopback cannot prove reachability through the AP. */
    @Throws(IOException::class)
    fun query(ip: String, expected: Map<DiscoveryService, DiscoveryEndpoint>): Replies {
        val address = InetAddress.getByName(ip)
        val iface = NetworkInterface.getByInetAddress(address) ?: throw IOException("Network changed")
        val destination = InetSocketAddress("224.0.0.251", 5353)
        val replies = Replies(address.address)
        if (expected.isEmpty()) return replies
        MulticastSocket(null).use { socket ->
            socket.bind(InetSocketAddress(address, 0))
            socket.networkInterface = iface
            socket.timeToLive = 255
            // The temporary membership also refreshes the interface's multicast subscription.
            socket.joinGroup(destination, iface)
            for (service in expected.keys) {
                val bytes = question(service)
                socket.send(DatagramPacket(bytes, bytes.size, destination))
            }
            val reply = DatagramPacket(ByteArray(9000), 9000)
            val end = System.nanoTime() + 1_200_000_000L
            repeat(64) {
                val left = end - System.nanoTime()
                if (left <= 0) return replies
                socket.soTimeout = (left / 1_000_000).toInt().coerceAtLeast(1)
                reply.length = reply.data.size
                try {
                    socket.receive(reply)
                } catch (_: SocketTimeoutException) {
                    return replies
                }
                if (reply.address == address && reply.port == 5353) {
                    replies.add(reply.data.copyOf(reply.length))
                    if (replies.resolved(expected).size == expected.size) return replies
                }
            }
        }
        return replies
    }
}
