package com.quickscreen.tv.service

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Test

class TvServicePublisherTest {
    @Test fun refreshUsesOnlyCurrentInterfaceAndDoesNotMistakeLoopbackForAnExternalClient() {
        val ip = "192.0.2.1"
        val peer = "192.0.2.2"
        assertEquals(null, externalRecordAge(ip, ip, ip, 0))
        assertEquals(null, externalRecordAge(ip, ip, "127.0.0.1", 0))
        assertEquals(null, externalRecordAge(ip, ip, null, 0))
        assertEquals(15_000L, externalRecordAge(ip, ip, peer, 15_000))
        assertEquals(null, externalRecordAge(ip, ip, peer, 15_001))
        assertEquals(null, externalRecordAge(ip, ip, peer, -1))
        assertEquals(null, externalRecordAge(ip, peer, peer, 0))
        assertEquals(null, externalRecordAge(ip, "", peer, 0))
    }

    @Test fun preservesAdvertisedIdentityPortAndBinaryTxtAcrossAllThreeServices() {
        for (service in DiscoveryService.entries) {
            val name = if (service == DiscoveryService.RAOP) "001122334455@会议室 A" else "会议室 A"
            val bytes = byteArrayOf(1, 0, -1)
            val ad = lanService(service.type, name, 4567, linkedMapOf("data" to bytes, "empty" to byteArrayOf()))
            assertEquals(service.type + "local.", ad.type)
            assertEquals(name, ad.name)
            assertEquals(4567, ad.port)
            assertArrayEquals(
                byteArrayOf(8) + "data=".toByteArray() + bytes + byteArrayOf(6) + "empty=".toByteArray(),
                ad.textBytes,
            )
        }
    }
}
