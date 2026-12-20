package com.quickscreen.tv.service

import java.io.IOException
import java.net.*
import org.junit.Assert.*
import org.junit.Test

class MulticastMembershipTest {
    @Test fun failedJoinRetriesWithoutDroppingMembershipAgain() {
        val events = mutableListOf<String>()
        val link = NetworkInterface.getByInetAddress(InetAddress.getLoopbackAddress())
        val endpoint = InetSocketAddress("224.0.0.251", 5353)
        val subscription = MulticastMembership()
        val socket = object : MulticastSocket(null) {
            override fun leaveGroup(group: SocketAddress, netIf: NetworkInterface) {
                events.add("leave")
            }
            override fun joinGroup(group: SocketAddress, netIf: NetworkInterface) {
                events.add("join")
                if (events.size == 2) throw IOException("transient error")
            }
        }
        socket.use {
            assertThrows(IOException::class.java) { subscription.renew(it, endpoint, link) }
            assertTrue(subscription.pending)
            subscription.renew(it, endpoint, link)
            assertFalse(subscription.pending)
            assertEquals(listOf("leave", "join", "join"), events)
        }
    }
}
