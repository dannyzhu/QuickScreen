package com.quickscreen.tv.service

import java.io.IOException
import java.net.InetSocketAddress
import java.net.MulticastSocket
import java.net.NetworkInterface

/** Worker-confined. Preserve the bound socket, listening thread and all registrations. */
internal class MulticastMembership {
    var pending = false
        private set

    fun renew(socket: MulticastSocket, group: InetSocketAddress, link: NetworkInterface) {
        if (!pending) {
            try {
                socket.leaveGroup(group, link)
                pending = true
            } catch (_: IOException) {
                // The membership may already be gone. Still try to join.
            }
        }
        // If the leave succeeded but the join fails, retry only the join on the next idle tick.
        socket.joinGroup(group, link)
        pending = false
    }
}
