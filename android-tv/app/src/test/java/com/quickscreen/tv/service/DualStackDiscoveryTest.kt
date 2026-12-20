package com.quickscreen.tv.service

import java.net.InetAddress
import javax.jmdns.impl.DNSOutgoing
import javax.jmdns.impl.DNSRecord
import javax.jmdns.impl.HostInfo
import javax.jmdns.impl.constants.DNSConstants
import javax.jmdns.impl.constants.DNSRecordClass
import org.junit.Assert.assertEquals
import org.junit.Test

class DualStackDiscoveryTest {
    private val name = "qs-test.local."
    private val v4 = InetAddress.getByAddress(name, InetAddress.getByName("192.0.2.1").address)
    private val v6 = InetAddress.getByName("fe80::1234")
    private fun response(ttl: Int = 120, flags: Int = DNSConstants.FLAGS_QR_RESPONSE) =
        DNSOutgoing(flags).apply {
            val host = HostInfo.newHostInfo(v4, null, name)
            addAnswer(host.answers(DNSRecordClass.CLASS_IN, true, ttl).single(), 0L)
        }

    @Test fun addsOnlyOneMatchingLinkLocalAddressIncludingOnGoodbye() {
        for (ttl in listOf(120, 0)) {
            val packet = response(ttl)
            repeat(2) { addLocalIpv6(packet, name, listOf(v4, InetAddress.getByName("2001:db8::5"), v6)) }
            val extra = packet.allAnswers.filterIsInstance<DNSRecord.IPv6Address>().single()
            assertEquals(name, extra.name)
            assertEquals(v6.address.toList(), packet.data().takeLast(16))
            assertEquals(ttl, extra.getTTL())
            assertEquals(2, packet.numberOfAnswers)
        }
    }

    @Test fun leavesIpv4OnlyLinksQueriesAndUnrelatedHostsIntact() {
        val packet = response()
        addLocalIpv6(packet, name, listOf(v4, InetAddress.getByName("::1"), InetAddress.getByName("2001:db8::5")))
        addLocalIpv6(packet, "another.local.", listOf(v6))
        assertEquals(1, packet.numberOfAnswers)
        val query = response(flags = 0)
        addLocalIpv6(query, name, listOf(v6))
        assertEquals(1, query.numberOfAnswers)
    }
}
