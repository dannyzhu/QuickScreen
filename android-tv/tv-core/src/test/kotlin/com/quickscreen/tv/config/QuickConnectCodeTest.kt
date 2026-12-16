package com.quickscreen.tv.config

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertThrows
import org.junit.jupiter.api.Test

class QuickConnectCodeTest {

    @Test
    fun `encodes and decodes canonical 192_168_1_88 default port 9870 to 000-5CC`() {
        val code = QuickConnectCode.encode("192.168.1.88", 9870)
        assertEquals("000-5CC", code)

        val decoded = QuickConnectCode.decode("000-5CC")
        assertEquals(ConnectTarget("192.168.1.88", 9870), decoded)
    }

    @Test
    fun `encodes and decodes 192_168 subnet with non-default port offset`() {
        val code = QuickConnectCode.encode("192.168.10.42", 9875)
        val decoded = QuickConnectCode.decode(code)
        assertEquals(ConnectTarget("192.168.10.42", 9875), decoded)
    }

    @Test
    fun `encodes and decodes 10_x and 172_16_to_31 private subnets`() {
        val code10 = QuickConnectCode.encode("10.20.30.40", 9870)
        assertEquals(ConnectTarget("10.20.30.40", 9870), QuickConnectCode.decode(code10))

        val code172 = QuickConnectCode.encode("172.24.5.99", 9870)
        assertEquals(ConnectTarget("172.24.5.99", 9870), QuickConnectCode.decode(code172))
    }

    @Test
    fun `normalizes Crockford lookalike characters case and hyphen`() {
        // 'O' -> '0', lowercase, no hyphen
        assertEquals(ConnectTarget("192.168.1.88", 9870), QuickConnectCode.decode("ooo5cc"))
        // 'I' and 'L' -> '1'
        val target = QuickConnectCode.encode("192.168.0.1", 9870)
        val withLookalike = target.replace('1', 'l').lowercase().replace("-", "")
        assertEquals(ConnectTarget("192.168.0.1", 9870), QuickConnectCode.decode(withLookalike))
    }

    @Test
    fun `rejects tampered checksum and public IPv4 addresses`() {
        assertThrows(QuickConnectCodeException::class.java) {
            QuickConnectCode.decode("000-5CD")
        }
        assertThrows(QuickConnectCodeException::class.java) {
            QuickConnectCode.encode("8.8.8.8", 9870)
        }
        assertThrows(QuickConnectCodeException::class.java) {
            QuickConnectCode.encode("172.32.0.1", 9870)
        }
    }

    @Test
    fun `parseTarget accepts quick code IP and IP with port`() {
        assertEquals(ConnectTarget("192.168.1.88", 9870), QuickConnectCode.parseTarget("000-5CC"))
        assertEquals(ConnectTarget("192.168.1.88", 9870), QuickConnectCode.parseTarget("192.168.1.88"))
        assertEquals(ConnectTarget("10.20.3.45", 9875), QuickConnectCode.parseTarget("10.20.3.45:9875"))
    }
}
