package com.quickscreen.tv.security

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertNotNull
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test

class ManagedPairingRegistryTest {

    @Test
    fun `creates approves polls and validates pairing token while rejecting wrong poll secret`() {
        var now = 1_000_000L
        val registry = ManagedPairingRegistry(clockMillis = { now })

        val creation = registry.createRequest(
            clientLabel = "Alice's iPhone",
            remoteAddress = "192.168.1.42",
            requestTtlMs = 120_000L,
        )
        assertEquals(6, creation.request.verificationCode.length)
        assertTrue(creation.request.verificationCode.all { it.isDigit() })
        assertEquals(1, registry.pendingRequests.value.size)
        assertEquals(0, registry.approvedSessions.value.size)

        // Pending before approval
        val pendingPoll = registry.pollStatus(creation.request.requestId, creation.pollSecret)
        assertTrue(pendingPoll is PairingPollResult.Pending)

        // Wrong poll secret returns NotFound
        assertEquals(
            PairingPollResult.NotFound,
            registry.pollStatus(creation.request.requestId, "wrong-secret"),
        )

        // Approve on TV
        val approved = registry.approveRequest(creation.request.requestId, sessionTtlMs = 30 * 60_000L)
        assertNotNull(approved)
        assertEquals("Alice's iPhone", approved!!.clientLabel)
        assertEquals("192.168.1.42", approved.remoteAddress)
        assertEquals(0, registry.pendingRequests.value.size)
        assertEquals(1, registry.approvedSessions.value.size)

        // Wrong poll secret STILL cannot retrieve approved token
        assertEquals(
            PairingPollResult.NotFound,
            registry.pollStatus(creation.request.requestId, "wrong-secret"),
        )

        // Correct poll secret receives token + session
        val pollApproved = registry.pollStatus(creation.request.requestId, creation.pollSecret)
        assertTrue(pollApproved is PairingPollResult.Approved)
        val token = (pollApproved as PairingPollResult.Approved).pairingToken
        assertTrue(registry.isValidPairingToken(token))
        assertEquals(approved.sessionId, registry.findSessionByToken(token)?.sessionId)
        assertFalse(registry.isValidPairingToken("other-browser-token"))
        assertNull(registry.findSessionByToken(null))

        // Session expires after TTL
        now += 30 * 60_000L + 1L
        assertFalse(registry.isValidPairingToken(token))
        assertNull(registry.findSessionByToken(token))
        assertEquals(0, registry.approvedSessions.value.size)
        assertEquals(
            PairingPollResult.Expired,
            registry.pollStatus(creation.request.requestId, creation.pollSecret),
        )
    }

    @Test
    fun `handles request rejection expiration and selective or global session revocation with listeners`() {
        var now = 5_000_000L
        val registry = ManagedPairingRegistry(clockMillis = { now })
        val revokedEvents = mutableListOf<String?>()
        registry.addRevocationListener { sessionId -> revokedEvents += sessionId }

        // Rejection flow
        val rejectedReq = registry.createRequest("Intruder Tab", "192.168.1.99")
        assertTrue(registry.rejectRequest(rejectedReq.request.requestId))
        assertFalse(registry.rejectRequest(rejectedReq.request.requestId))
        assertEquals(
            PairingPollResult.Rejected,
            registry.pollStatus(rejectedReq.request.requestId, rejectedReq.pollSecret),
        )
        assertNull(registry.approveRequest(rejectedReq.request.requestId))

        // Expiration flow
        val expiringReq = registry.createRequest("Slow Tab", "192.168.1.88", requestTtlMs = 10_000L)
        now += 10_001L
        assertEquals(
            PairingPollResult.Expired,
            registry.pollStatus(expiringReq.request.requestId, expiringReq.pollSecret),
        )
        assertNull(registry.approveRequest(expiringReq.request.requestId))

        // Two approved sessions -> revoke A leaves B valid -> revokeAll invalidates B
        val reqA = registry.createRequest("Browser A", "192.168.1.10")
        val reqB = registry.createRequest("Browser B", "192.168.1.11")
        val sessA = registry.approveRequest(reqA.request.requestId)!!
        val sessB = registry.approveRequest(reqB.request.requestId)!!
        val tokA = (registry.pollStatus(reqA.request.requestId, reqA.pollSecret) as PairingPollResult.Approved).pairingToken
        val tokB = (registry.pollStatus(reqB.request.requestId, reqB.pollSecret) as PairingPollResult.Approved).pairingToken

        assertTrue(registry.revokeSession(sessA.sessionId))
        assertFalse(registry.isValidPairingToken(tokA))
        assertTrue(registry.isValidPairingToken(tokB))
        assertEquals(listOf(sessA.sessionId), revokedEvents)
        assertEquals(
            PairingPollResult.Expired,
            registry.pollStatus(reqA.request.requestId, reqA.pollSecret),
        )

        registry.revokeAll()
        assertFalse(registry.isValidPairingToken(tokB))
        assertEquals(0, registry.approvedSessions.value.size)
        assertEquals(listOf(sessA.sessionId, null), revokedEvents)
    }
}
