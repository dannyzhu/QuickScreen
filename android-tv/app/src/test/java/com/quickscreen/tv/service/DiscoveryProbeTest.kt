package com.quickscreen.tv.service

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class DiscoveryProbeTest {
    @Test fun acceptsOnlyLivePtrAnswersForTheRegisteredInstanceIncludingDnsCompression() {
        val q = DiscoveryService.AIRPLAY
        val query = DiscoveryProbe.question(q)
        val reply = query.copyOf().apply {
            this[2] = 0x84.toByte()
            this[7] = 1
        } + byteArrayOf(
            0xc0.toByte(), 12, 0, 12, 0, 1, 0, 0, 0, 120, 0, 6,
            3, 84, 46, 86, 0xc0.toByte(), 12,
        )
        fun matches(packet: ByteArray) = DiscoveryProbe.answers(packet, q, "t.V")
        assertTrue(matches(reply))
        assertFalse(matches(query))
        assertFalse(DiscoveryProbe.answers(reply, q, "other"))
        assertFalse(DiscoveryProbe.answers(reply, DiscoveryService.RAOP, "T.V"))
        assertFalse(matches(reply.copyOf().apply { this[query.size + 9] = 0 }))
        assertFalse(matches(reply.copyOf().apply { this[query.size + 1] = query.size.toByte() }))
        for (n in reply.indices) assertFalse(matches(reply.copyOf(n)))
    }
}
