package com.quickscreen.tv.media

import org.junit.Assert.*
import org.junit.Test

class DirectBufferPolicyTest {
    @Test fun comparesRelativeArrivalAndPtsThenShrinksSlowlyAfterBurst() {
        val policy = DirectBufferPolicy()
        fun packet(pts: Long, arrived: Long) = policy.arrival(pts, 9_000_000_000L + arrived * 1_000_000)
        for (i in 0L..200 step 10) packet(pts = i, arrived = i)
        assertEquals(40, policy.targetMs)
        assertEquals(0.0, policy.jitterMs, 0.001)
        packet(210, 295)
        assertTrue(policy.jitterMs > 0)
        assertTrue(policy.targetMs in 60..90)
        val raised = policy.targetMs
        packet(220, 305)
        assertTrue(policy.targetMs >= raised - 1)
        for (i in 230L..20_000 step 10) packet(i, i + 85)
        assertEquals(40, policy.targetMs)
        policy.underrun()
        assertTrue(policy.targetMs > 40)
        repeat(30) { policy.underrun() }
        assertEquals(90, policy.targetMs)
        packet(10, 25_000)
        assertEquals(0.0, policy.jitterMs, 0.001)
        assertEquals(40, policy.targetMs)
    }

    @Test fun catchUpUsesBoundedStepsAndHysteresisUntilBackAtTarget() {
        val policy = DirectBufferPolicy()
        assertEquals(1f, policy.speed(69))
        assertEquals(1.03f, policy.speed(75))
        assertEquals(1.05f, policy.speed(130))
        assertEquals(1.10f, policy.speed(230))
        assertEquals(1.10f, policy.speed(900))
        assertEquals(1.03f, policy.speed(58))
        assertEquals(1f, policy.speed(50))
        assertEquals(1f, policy.speed(58))
        assertEquals(1f, policy.speed(0))
    }
}
