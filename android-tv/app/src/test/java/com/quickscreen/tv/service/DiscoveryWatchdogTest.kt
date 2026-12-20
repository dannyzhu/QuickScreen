package com.quickscreen.tv.service

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class DiscoveryWatchdogTest {
    @Test fun onlyTheMissingServiceIsRepairedAfterThreeConsecutiveMisses() {
        for (service in DiscoveryService.entries) {
            val watchdog = DiscoveryWatchdog()
            fun sample(seconds: Long, missing: Set<DiscoveryService>) =
                watchdog.sample(seconds * 1000, "wifi", true, missing)
            val lost = setOf(service)
            assertNull(sample(0, lost))
            assertNull(sample(20, lost))
            assertNull(sample(40, emptySet()))
            assertNull(sample(60, lost))
            assertNull(sample(80, lost))
            assertEquals(lost, sample(100, lost)?.services)
        }
    }

    @Test fun reconnectIncludingSameIpWaitsForStableIdleLink() {
        val w = DiscoveryWatchdog()
        val all = DiscoveryService.entries.toSet()
        assertNull(w.sample(0, "wifi", true, emptySet()))
        assertNull(w.sample(5000, null, true, null))
        assertNull(w.sample(10000, "wifi", true, null))
        assertNull(w.sample(14000, "wifi", true, null))
        assertNull(w.sample(15000, "wifi", false, null))
        assertEquals(all, w.sample(20000, "wifi", true, null)?.services)
        assertNull(w.sample(25000, "ethernet", true, null))
        assertNull(w.sample(30000, "ethernet", true, null))
        assertEquals(all, w.sample(80000, "ethernet", true, null)?.services)
        assertNull(w.sample(85000, "ethernet", true, null))
    }

    @Test fun repeatedMissesBackOffAndBusySamplesDoNotCount() {
        val w = DiscoveryWatchdog()
        val all = DiscoveryService.entries.toSet()
        val repairs = (0L..400L step 20).filter {
            w.sample(it * 1000, "wifi", it >= 60, all) != null
        }
        assertEquals(listOf(100L, 160L, 280L), repairs)
    }

    @Test fun localAnnouncementsAvoidPeriodicServiceGapsButDoNotSuppressActualRepairs() {
        val w = DiscoveryWatchdog()
        fun tick(now: Long, link: String = "wifi", missing: Set<DiscoveryService> = emptySet()) =
            w.sample(now, link, true, missing, wifi = true, selfAnnouncing = true)
        assertNull(tick(0))
        assertNull(tick(900_000))
        val direct = setOf(DiscoveryService.DIRECT)
        assertNull(tick(920_000, missing = direct))
        assertNull(tick(940_000, missing = direct))
        assertEquals(DiscoveryRepair(direct, "missing"), tick(960_000, missing = direct))
        assertNull(tick(1_030_000, "new-link"))
        assertEquals("network", tick(1_035_000, "new-link")?.reason)
    }

    @Test fun wifiRefreshIsBoundedEvenWhenLocalLoopbackLooksHealthy() {
        val w = DiscoveryWatchdog()
        assertNull(w.sample(0, "wifi", true, emptySet(), wifi = true))
        assertNull(w.sample(899_999, "wifi", true, emptySet(), wifi = true))
        assertNull(w.sample(900_000, "wifi", false, emptySet(), wifi = true))
        assertEquals("renew", w.sample(905_000, "wifi", true, emptySet(), wifi = true)?.reason)
        assertNull(w.sample(910_000, "wifi", true, emptySet(), wifi = true))
        assertNull(w.sample(2_000_000, "wifi", true, emptySet(), wifi = false))
    }

    @Test fun localEchoMustBeProvenBeforeSilenceMeansFailure() {
        val probe = DiscoveryEvidence()
        val all = DiscoveryService.entries.toSet()
        val direct = setOf(DiscoveryService.DIRECT)
        val airplay = setOf(DiscoveryService.AIRPLAY)
        // Some NSD implementations never respond to queries from the same host.
        assertEquals(emptySet<DiscoveryService>(), probe.missing("a", all, all, all))
        assertEquals(emptySet<DiscoveryService>(), probe.missing("a", all, all, all - direct))
        assertEquals(direct, probe.missing("a", all, all, all))
        assertEquals(airplay, probe.missing("b", all, all - airplay, all - airplay))
    }
}
