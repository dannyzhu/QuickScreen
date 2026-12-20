package com.quickscreen.tv.service

import org.junit.Assert.*
import org.junit.Test

class MulticastReceptionTest {
    private val watch = MulticastReception()
    private fun tick(s: Long, peer: Boolean = false, idle: Boolean = true) =
        watch.tick(s * 1000, peer, idle)

    @Test fun localLoopbackCanStayHealthyThroughAnExternalOutage() {
        val ip = "192.0.2.71"
        val types = DiscoveryService.entries.toSet()
        val local = DiscoveryEvidence()
        assertTrue(local.missing(ip, types, types, emptySet(), types).isEmpty())
        tick(0, peer = true)
        for (s in listOf(16L, 24L, 32L)) {
            assertTrue(local.missing(ip, types, types, emptySet(), types).isEmpty())
            assertTrue(needsDiscoveryAnnouncement(ip, ip, listOf(ip)))
            val action = tick(s)
            assertTrue(action.query)
            assertFalse(action.rejoin)
        }
        assertTrue(tick(40).rejoin)
        assertFalse(tick(42).rejoin)
        assertFalse(tick(44, peer = true).announce)
    }

    @Test fun quietNetworkDoesNotEnterARepairLoopAndBusyResetsMisses() {
        for (s in 0L..200L step 2) assertFalse(tick(s).rejoin)
        tick(202, peer = true)
        tick(218)
        tick(226)
        tick(234)
        assertFalse(tick(242, idle = false).rejoin)
        assertTrue(tick(244).query)
        assertFalse(tick(252).rejoin)
        tick(260)
        assertTrue(tick(268).rejoin)
        for (s in 270L..326L step 2) assertFalse(tick(s).rejoin)
    }

    @Test fun freshPeerCancelsPendingRepairAndNewResponderHasNoOldEvidence() {
        tick(0, peer = true)
        tick(16)
        tick(24)
        tick(32)
        assertFalse(tick(40, peer = true).rejoin)
        assertFalse(tick(42).rejoin)
        val replacement = MulticastReception()
        for (s in 50L..130L step 2) assertFalse(replacement.tick(s * 1000, false, true).rejoin)
    }

    @Test fun senderQueriesAreForLocalAirplayAndGoToTheMulticastGroup() {
        val packet = airPlayDiscoveryQuestion()
        assertFalse(packet.isResponse)
        assertEquals("_airplay._tcp.local.", packet.questions.single().name)
        assertFalse(packet.questions.single().isUnique)
        assertTrue(packet.data().contentEquals(DiscoveryProbe.question(DiscoveryService.AIRPLAY)))
    }
}
