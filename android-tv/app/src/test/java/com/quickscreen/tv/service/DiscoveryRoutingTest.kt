package com.quickscreen.tv.service

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class DiscoveryRoutingTest {
    @Test fun chooseFromLinkCapabilitiesWithoutModelNames() {
        assertEquals(DiscoveryPath.LOCAL, discoveryPath(wifi = true, multicast = true, platform = true))
        assertEquals(DiscoveryPath.SYSTEM, discoveryPath(wifi = false, multicast = true, platform = true))
        assertEquals(DiscoveryPath.SYSTEM, discoveryPath(wifi = true, multicast = false, platform = true))
        assertEquals(DiscoveryPath.LOCAL, discoveryPath(wifi = false, multicast = true, platform = false))
    }

    @Test fun repeatedVerifiedFailureChangesTheWholeRouteOnceAfterTargetedRepair() {
        val policy = DiscoveryWatchdog()
        val lost = setOf(DiscoveryService.AIRPLAY)
        val actions = (0L..600L step 20).mapNotNull {
            policy.sample(it * 1000, "wifi", true, lost, canSwitch = true)
        }
        assertEquals(DiscoveryRepair(lost, "missing"), actions.first())
        assertEquals(DiscoveryRepair(DiscoveryService.entries.toSet(), "switch"), actions[1])
        assertEquals(1, actions.count { it.reason == "switch" })
    }

    @Test fun successOrBusyOrChangedNetworkBreaksTheFailureSequence() {
        for (interrupt in listOf("healthy", "busy", "roam")) {
            val policy = DiscoveryWatchdog()
            val all = DiscoveryService.entries.toSet()
            val actions = (0L..120L step 20).mapNotNull { time ->
                policy.sample(time * 1000,
                    if (interrupt == "roam" && time >= 60) "lan" else "wifi",
                    !(interrupt == "busy" && time == 60L),
                    if (interrupt == "healthy" && time == 60L) emptySet() else all,
                    canSwitch = true)
            }
            assertFalse(actions.any { it.reason == "switch" })
        }
    }

    @Test fun lockAndProbeFailuresAloneCannotForceAnAlternateBackend() {
        val policy = DiscoveryWatchdog()
        val actions = (0L..200L step 20).mapNotNull {
            policy.sample(it * 1000, "wifi", true, DiscoveryService.entries.toSet(), canSwitch = false)
        }
        assertTrue(actions.isNotEmpty())
        assertTrue(actions.all { it.reason == "missing" })
    }
}
