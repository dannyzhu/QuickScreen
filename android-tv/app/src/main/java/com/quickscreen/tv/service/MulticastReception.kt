package com.quickscreen.tv.service

import javax.jmdns.impl.DNSOutgoing
import javax.jmdns.impl.DNSQuestion
import javax.jmdns.impl.constants.DNSConstants
import javax.jmdns.impl.constants.DNSRecordClass
import javax.jmdns.impl.constants.DNSRecordType

internal fun airPlayDiscoveryQuestion() = DNSOutgoing(DNSConstants.FLAGS_QR_QUERY).apply {
    addQuestion(DNSQuestion.newQuestion(
        DiscoveryService.AIRPLAY.type + "local.", DNSRecordType.TYPE_PTR, DNSRecordClass.CLASS_IN, false,
    ))
}

/** Per responder. Local probes never count as proof of external multicast reception. */
internal class MulticastReception {
    data class Action(
        val announce: Boolean = false,
        val query: Boolean = false,
        val rejoin: Boolean = false,
        val rebuild: Boolean = false,
        val recovered: Boolean = false,
        val ipv4Fallback: Boolean = false,
    )

    var observed = false
        private set
    private var probes = 0
    private var probeAt = 0L
    private var repairAt = 0L
    private var delayMs = 60_000L
    private var recovering = false
    private var rebuilt = false
    var fallback = false
        private set
    private var healthySince: Long? = null
    fun stable(now: Long) = healthySince?.let { now - it >= 20_000L } == true
    private var announceAt = 0L

    // recentPeer means a fresh packet from another host, not a cached service which is merely unexpired.
    fun tick(now: Long, recentPeer: Boolean, idle: Boolean): Action {
        if (recentPeer) {
            val since = healthySince ?: now.also { healthySince = it }
            // Require more than a single 15-second cache observation to restore AAAA.
            if (idle && now - since >= 20_000L) {
                fallback = false
                rebuilt = false
            }
            val recovered = recovering
            observed = true
            recovering = false
            probes = 0
            probeAt = 0L
            delayMs = 60_000L
            return Action(recovered = recovered, ipv4Fallback = fallback)
        }
        healthySince = null
        // Bound the wait for complete unsolicited answers when incoming queries get lost.
        val announce = now >= announceAt
        if (announce) announceAt = now + if (observed && idle) 2_000L else 4_000L
        if (!idle) {
            probes = 0
            probeAt = 0L
            return Action(announce, ipv4Fallback = fallback)
        }
        if (now < probeAt) return Action(announce, ipv4Fallback = fallback)
        // A quiet network with no other responders is valid. Keep looking for a baseline.
        if (!observed || now < repairAt) {
            probeAt = now + 30_000L
            return Action(announce, query = true, ipv4Fallback = fallback)
        }
        probeAt = now + 8_000L
        if (probes < 3) {
            probes++
            return Action(announce, query = true, ipv4Fallback = fallback)
        }
        probes = 0
        val rebuild = recovering && !rebuilt
        if (rebuild) rebuilt = true
        recovering = true
        fallback = true
        repairAt = now + delayMs
        delayMs = (delayMs * 2).coerceAtMost(900_000L)
        return Action(announce = true, query = true, rejoin = true, rebuild = rebuild, ipv4Fallback = true)
    }
}
