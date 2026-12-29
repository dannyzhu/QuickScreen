package com.quickscreen.tv.service

import com.quickscreen.tv.config.DiscoveryMode
import com.quickscreen.tv.web.DiscoveryStatus
import org.junit.Assert.*
import org.junit.Test

class DiscoveryStatusTest {
    @Test fun hudDoesNotClaimRemoteConnectivityFromLocalSuccess() {
        val s = DiscoveryStatus(backend = "local", applied = DiscoveryMode.AUTO, addresses = "ipv4",
            reception = "silent", fallback = true, local = "ok", lastPeerSeconds = 60, repairs = 2)
        val line = s.hudLine()
        for (word in listOf("IPv4", "降级", "本机通过", "外部", "60s", "恢复尝试 2")) assertTrue(line, word in line)
        assertTrue("暂停" in s.copy(busy = true).hudLine())
        assertFalse("正常" in DiscoveryStatus().hudLine())
        assertTrue("系统" in DiscoveryStatus(backend = "system").hudLine())
    }
}
