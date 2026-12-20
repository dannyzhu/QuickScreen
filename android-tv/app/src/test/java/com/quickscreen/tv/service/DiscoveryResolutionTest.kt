package com.quickscreen.tv.service

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class DiscoveryResolutionTest {
    private val type = DiscoveryService.AIRPLAY
    private val query = DiscoveryProbe.question(type)
    private val address = byteArrayOf(10, 0, 0, 8)
    private val endpoint = DiscoveryEndpoint("TV", 5000)
    private val service = byteArrayOf(0xc0.toByte(), 12)
    private val instance = byteArrayOf(2, 84, 86) + service
    private val host = byteArrayOf(1, 97, 0xc0.toByte(), 26)
    private fun record(owner: ByteArray, type: Int, data: ByteArray) =
        owner + byteArrayOf(0, type.toByte(), 0, 1, 0, 0, 0, 120, 0, data.size.toByte()) + data
    private val ptr = record(service, 12, instance)
    private val txt = record(instance, 16, byteArrayOf(3, 97, 61, 98))
    private val srv = record(instance, 33, byteArrayOf(0, 0, 0, 0, 19, 0x88.toByte()) + host)
    private val a = record(host, 1, address)
    private fun packet(vararg records: ByteArray) = query.copyOf().apply {
        this[2] = 0x84.toByte()
        this[7] = 1
        this[11] = (records.size - 1).toByte()
    } + records.reduce(ByteArray::plus)

    @Test fun splitResponsesResolveOnlyTheCorrectInstancePortAndInterface() {
        val replies = DiscoveryProbe.Replies(address)
        replies.add(packet(ptr, srv, txt))
        assertTrue(replies.resolved(mapOf(type to endpoint)).isEmpty())
        replies.add(packet(record(host, 1, byteArrayOf(10, 0, 0, 9))))
        assertTrue(replies.resolved(mapOf(type to endpoint)).isEmpty())
        replies.add(packet(a))
        assertEquals(setOf(type), replies.resolved(mapOf(type to endpoint)))
        assertTrue(replies.resolved(mapOf(type to endpoint.copy(port = 5001))).isEmpty())
        assertTrue(replies.resolved(mapOf(type to endpoint.copy(name = "other"))).isEmpty())
    }

    @Test fun incompleteTxtAndTruncatedRecordsDoNotResolve() {
        for (data in listOf(packet(ptr, srv, a), packet(ptr, srv, a, record(instance, 16, byteArrayOf(9, 97))),
            packet(ptr, srv, a, txt).dropLast(1).toByteArray())) {
            val replies = DiscoveryProbe.Replies(address)
            replies.add(data)
            assertTrue(replies.resolved(mapOf(type to endpoint)).isEmpty())
        }
    }

    @Test fun ptrOnlyRespondersAreNotBrokenUntilFullAnswersHaveBeenObserved() {
        val seen = DiscoveryEvidence()
        val all = setOf(type)
        fun check(link: String, replies: Set<DiscoveryService>) =
            seen.missing(link, all, all, emptySet(), replies)
        assertTrue(check("old", emptySet()).isEmpty())
        assertTrue(check("old", all).isEmpty())
        assertEquals(all, check("old", emptySet()))
        assertTrue(check("new", emptySet()).isEmpty())
    }
}
