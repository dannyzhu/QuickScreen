package com.quickscreen.tv.coordinator

import com.quickscreen.tv.config.QuickScreenConfig
import com.quickscreen.tv.config.RoomConfig
import com.quickscreen.tv.config.SecurityConfig
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test

@OptIn(ExperimentalCoroutinesApi::class)
class CastSessionCoordinatorTest {

    @Test
    fun diagnosticsAreOptInAndOnlyPublishedAfterTheNativePinPolicy() = runTest {
        val initial = QuickScreenConfig()
        val coordinator = CastSessionCoordinator(initial, this)
        var authorizedWhenPinApplied: Boolean? = null
        coordinator.addPolicyListener { _, _ -> authorizedWhenPinApplied = coordinator.diagnosticsEnabled.value }
        assertFalse(coordinator.diagnosticsEnabled.value)
        coordinator.onConfigUpdated(initial.copy(security = SecurityConfig(castPinEnabled = true, diagnosticsEnabled = true)))
        assertEquals(false, authorizedWhenPinApplied)
        assertTrue(coordinator.diagnosticsEnabled.value)
        coordinator.onConfigUpdated(initial)
        assertFalse(coordinator.diagnosticsEnabled.value)
    }

    private class RecordingSink : EngineEventSink {
        val events = mutableListOf<String>()

        override fun onPreemptQsd(sessionId: String, byClientName: String) {
            events += "preempt_qsd:$sessionId:$byClientName"
        }

        override fun onStopAirPlayMirror(reason: String) {
            events += "stop_ap_mirror:$reason"
        }

        override fun onStopAirPlayVideo(reason: String) {
            events += "stop_ap_video:$reason"
        }

        override fun onStopDlnaVideo(reason: String) {
            events += "stop_dlna_video:$reason"
        }

        override fun onStopAirPlayAudio(reason: String) {
            events += "stop_ap_audio:$reason"
        }

        override fun onSessionEnded(sessionId: String, reason: String) {
            events += "ended:$sessionId:$reason"
        }

        override fun onPolicyChanged(requiredPin: String?, preemptionPolicy: String) {
            events += "policy:${requiredPin ?: "none"}:$preemptionPolicy"
        }

        override fun onExternalBusyChanged(activeAirPlayCaster: String?) {
            events += "external_busy:${activeAirPlayCaster ?: "none"}"
        }
    }

    private class RecordingAdvertiser : MdnsAdvertiser {
        data class Publication(val broadcastName: String, val txt: Map<String, String>)
        val publications = mutableListOf<Publication>()

        override fun publish(broadcastName: String, txtRecords: Map<String, String>) {
            publications += Publication(broadcastName, txtRecords)
        }
    }

    @Test
    fun `admits QSD directly when PIN disabled and supports mode and audio updates`() = runTest {
        val sink = RecordingSink()
        val advertiser = RecordingAdvertiser()
        val coordinator = CastSessionCoordinator(
            initialConfig = QuickScreenConfig(),
            scope = this,
            engineSink = sink,
            mdnsAdvertiser = advertiser,
        )

        assertEquals(CastState.IDLE, coordinator.state.value.state)

        val result = coordinator.requestQsdSession(
            IncomingQsdSession(
                clientId = "mac-1",
                clientName = "Danny's MacBook Pro",
                supportedCodecs = listOf("h265", "h264"),
                desiredMode = "extend",
                width = 1920,
                height = 1080,
                fps = 60,
                audioEnabled = true,
            ),
        )

        val admitted = result as SessionAdmission.Admitted
        assertEquals("h265", admitted.selectedCodec)
        assertEquals(15, admitted.gracePeriodSec)
        assertEquals(CastState.CASTING_QSD, coordinator.state.value.state)
        assertEquals("Danny's MacBook Pro", coordinator.state.value.activeCaster)
        assertEquals("extend", coordinator.state.value.activeMode)

        assertTrue(coordinator.switchQsdMode(admitted.sessionId, "mirror", 1920, 1200, 60))
        assertEquals("mirror", coordinator.state.value.activeMode)
        assertTrue(coordinator.setQsdAudio(admitted.sessionId, false))
        assertEquals(false, coordinator.state.value.audioEnabled)
    }

    @Test
    fun `admits app_window QSD session and supports live SWITCH_MODE transitions across all three modes`() = runTest {
        val coordinator = CastSessionCoordinator(
            initialConfig = QuickScreenConfig(),
            scope = this,
        )

        val admitted = coordinator.requestQsdSession(
            IncomingQsdSession(
                clientId = "mac-app-win",
                clientName = "Danny's MacBook Pro",
                supportedCodecs = listOf("h265", "h264"),
                desiredMode = "app_window",
                width = 1600,
                height = 1000,
                fps = 60,
                audioEnabled = true,
            ),
        ) as SessionAdmission.Admitted

        assertEquals(CastState.CASTING_QSD, coordinator.state.value.state)
        assertEquals("app_window", coordinator.state.value.activeMode)
        assertEquals(1600, coordinator.state.value.width)
        assertEquals(1000, coordinator.state.value.height)
        assertEquals(60, coordinator.state.value.fps)

        // app_window -> extend
        assertTrue(coordinator.switchQsdMode(admitted.sessionId, "extend", 3840, 2160, 60))
        assertEquals("extend", coordinator.state.value.activeMode)
        assertEquals(3840, coordinator.state.value.width)
        assertEquals(2160, coordinator.state.value.height)

        // extend -> app_window
        assertTrue(coordinator.switchQsdMode(admitted.sessionId, "app_window", 1440, 900, 60))
        assertEquals("app_window", coordinator.state.value.activeMode)
        assertEquals(1440, coordinator.state.value.width)
        assertEquals(900, coordinator.state.value.height)

        // app_window -> mirror
        assertTrue(coordinator.switchQsdMode(admitted.sessionId, "mirror", 1920, 1080, 60))
        assertEquals("mirror", coordinator.state.value.activeMode)
        assertEquals(1920, coordinator.state.value.width)
        assertEquals(1080, coordinator.state.value.height)

        // mirror -> app_window
        assertTrue(coordinator.switchQsdMode(admitted.sessionId, "app_window", 1280, 800, 60))
        assertEquals("app_window", coordinator.state.value.activeMode)
        assertEquals(1280, coordinator.state.value.width)
        assertEquals(800, coordinator.state.value.height)
    }

    @Test
    fun `enforces 4-digit PIN HMAC-SHA256 challenge matching independent vector`() = runTest {
        val expectedVector = "49ef219c67cbb4a8284804fe9f0f407d8a5ea3b301b6cc02007b2131a319ca0b"
        assertEquals(expectedVector, PinAuth.computeHmac("nonce-test-001", "4829"))

        val config = QuickScreenConfig(
            security = SecurityConfig(
                castPinEnabled = true,
                castPinMode = "static",
                castPinStatic = "4829",
            ),
        )
        val coordinator = CastSessionCoordinator(
            initialConfig = config,
            scope = this,
            nonceGenerator = { "nonce-test-001" },
        )

        val req = IncomingQsdSession(
            clientId = "mac-pin",
            clientName = "Guest Mac",
            supportedCodecs = listOf("h264"),
            desiredMode = "mirror",
        )
        val challenge = coordinator.requestQsdSession(req) as SessionAdmission.PinChallenge
        assertEquals("nonce-test-001", challenge.nonce)
        assertEquals("4829", challenge.displayedPin)
        assertEquals(CastState.PIN_CHALLENGE, coordinator.state.value.state)

        // Wrong HMAC fails and returns to IDLE
        val wrong = coordinator.verifyPin(challenge.challengeId, "0".repeat(64))
        assertTrue(wrong is SessionAdmission.Rejected)
        assertEquals("INVALID_PIN", (wrong as SessionAdmission.Rejected).code)
        assertEquals(CastState.IDLE, coordinator.state.value.state)

        // Retry with independent vector succeeds
        val challenge2 = coordinator.requestQsdSession(req) as SessionAdmission.PinChallenge
        val verified = coordinator.verifyPin(challenge2.challengeId, expectedVector)
        assertTrue(verified is SessionAdmission.Admitted)
        assertEquals(CastState.CASTING_QSD, coordinator.state.value.state)
    }

    @Test
    fun `handles 15s RECONNECT_GRACE countdown token resume and timeout expiry`() = runTest {
        val sink = RecordingSink()
        val coordinator = CastSessionCoordinator(
            initialConfig = QuickScreenConfig(),
            scope = this,
            engineSink = sink,
        )

        val admitted = coordinator.requestQsdSession(
            IncomingQsdSession("mac-1", "Studio Mac", listOf("h265"), "extend"),
        ) as SessionAdmission.Admitted

        // Drop connection -> enters 15s grace
        assertTrue(coordinator.onQsdConnectionLost(admitted.sessionId))
        assertEquals(CastState.RECONNECT_GRACE, coordinator.state.value.state)
        assertEquals(15, coordinator.state.value.graceRemainingSec)

        // Advance 5 seconds -> remaining is 10s
        advanceTimeBy(5_000)
        runCurrent()
        assertEquals(10, coordinator.state.value.graceRemainingSec)

        // Wrong token rejected while staying in grace
        assertEquals(
            ResumeResult.Rejected,
            coordinator.resumeQsdSession(admitted.sessionId, "wrong-token"),
        )
        assertEquals(CastState.RECONNECT_GRACE, coordinator.state.value.state)

        // Valid token resumes CASTING_QSD and cancels countdown
        assertEquals(
            ResumeResult.Resumed,
            coordinator.resumeQsdSession(admitted.sessionId, admitted.sessionToken),
        )
        assertEquals(CastState.CASTING_QSD, coordinator.state.value.state)
        assertEquals(0, coordinator.state.value.graceRemainingSec)

        // Drop again and let full 15s expire -> returns to IDLE
        assertTrue(coordinator.onQsdConnectionLost(admitted.sessionId))
        advanceTimeBy(15_000)
        runCurrent()
        assertEquals(CastState.IDLE, coordinator.state.value.state)
        assertNull(coordinator.state.value.activeCaster)
        assertTrue(sink.events.contains("ended:${admitted.sessionId}:grace_timeout"))
    }

    @Test
    fun `LAST_WINS preempts across AirPlay and QSD engines while notifying displaced engine`() = runTest {
        val sink = RecordingSink()
        val coordinator = CastSessionCoordinator(
            initialConfig = QuickScreenConfig(
                security = SecurityConfig(preemptionPolicy = "last_wins"),
            ),
            scope = this,
            engineSink = sink,
        )

        // 1. QSD starts
        val qsd1 = coordinator.requestQsdSession(
            IncomingQsdSession("mac-1", "Danny Mac", listOf("h265"), "extend"),
        ) as SessionAdmission.Admitted
        assertEquals(CastState.CASTING_QSD, coordinator.state.value.state)

        // 2. AirPlay Mirror preempts QSD
        val apMirror = coordinator.requestAirPlayMirror("Alice's iPhone")
        assertTrue(apMirror is SessionAdmission.Admitted)
        assertEquals(CastState.CASTING_AP_MIRROR, coordinator.state.value.state)
        assertEquals("Alice's iPhone", coordinator.state.value.activeCaster)
        assertTrue(sink.events.contains("preempt_qsd:${qsd1.sessionId}:Alice's iPhone"))

        // 3. AirPlay HLS Video preempts AirPlay Mirror
        val apVideo = coordinator.requestAirPlayVideo("Bob's iPad", "https://cdn.example/video.m3u8", 12.5)
        assertTrue(apVideo is SessionAdmission.Admitted)
        assertEquals(CastState.CASTING_AP_VIDEO, coordinator.state.value.state)
        assertEquals("https://cdn.example/video.m3u8", coordinator.state.value.activeMediaUrl)
        assertTrue(sink.events.contains("stop_ap_mirror:preempted_by_ap_video"))

        // 4. QSD preempts AirPlay Video
        val qsd2 = coordinator.requestQsdSession(
            IncomingQsdSession("win-1", "Workstation", listOf("h264"), "mirror"),
        )
        assertTrue(qsd2 is SessionAdmission.Admitted)
        assertEquals(CastState.CASTING_QSD, coordinator.state.value.state)
        assertTrue(sink.events.contains("stop_ap_video:preempted_by_qsd"))

        // 5. AirPlay RAOP Audio preempts QSD, then forceDisconnect returns to IDLE
        val apAudio = coordinator.requestAirPlayAudio("iPhone Music")
        assertTrue(apAudio is SessionAdmission.Admitted)
        assertEquals(CastState.CASTING_AP_AUDIO, coordinator.state.value.state)
        assertEquals("airplay_audio", coordinator.state.value.activeMode)

        coordinator.forceDisconnect()
        assertEquals(CastState.IDLE, coordinator.state.value.state)
        assertTrue(sink.events.contains("stop_ap_audio:force_disconnect"))
    }

    @Test
    fun testRecheckExternalDirectRespectsLockedAirPlay() = runTest {
        val coordinator = CastSessionCoordinator(
            initialConfig = QuickScreenConfig(security = SecurityConfig(preemptionPolicy = "first_locked")),
            scope = this,
        )
        assertTrue(coordinator.requestAirPlayMirror("Alice") is SessionAdmission.Admitted)
        coordinator.onExternalQsdStarted("session-2", "Bob", "h264", "mirror", 1280, 720, 30, true)
        assertEquals("Alice", coordinator.state.value.activeCaster)
    }

    @Test
    fun testRecheckExternalGraceClockProgresses() = runTest {
        val coordinator = CastSessionCoordinator(initialConfig = QuickScreenConfig(), scope = this)
        coordinator.onExternalQsdStarted("session-1", "Alice", "h264", "mirror", 1280, 720, 30, true)
        assertTrue(coordinator.onExternalQsdGraceStarted("session-1", 15))
        advanceTimeBy(5_000)
        runCurrent()
        assertEquals(10, coordinator.state.value.graceRemainingSec)
    }

    @Test
    fun testRecheckForceDisconnectRotatesDynamicPinOnce() = runTest {
        val pins = ArrayDeque(listOf("1122", "3344", "5566"))
        val coordinator = CastSessionCoordinator(
            initialConfig = QuickScreenConfig(security = SecurityConfig(castPinEnabled = true, castPinMode = "dynamic")),
            scope = this,
            dynamicPinGenerator = { pins.removeFirst() },
        )
        assertEquals("1122", coordinator.currentRequiredPin())
        coordinator.onExternalQsdStarted("session-1", "Alice", "h264", "mirror", 1280, 720, 30, true)
        assertTrue(coordinator.forceDisconnect())
        coordinator.onExternalQsdEnded("session-1", "force_disconnect")
        assertEquals("3344", coordinator.currentRequiredPin())
    }

    @Test
    fun `FIRST_LOCKED rejects competing QSD and AirPlay sessions while preserving active caster`() = runTest {
        val sink = RecordingSink()
        val coordinator = CastSessionCoordinator(
            initialConfig = QuickScreenConfig(
                security = SecurityConfig(preemptionPolicy = "first_locked"),
            ),
            scope = this,
            engineSink = sink,
        )

        val qsd1 = coordinator.requestQsdSession(
            IncomingQsdSession("mac-1", "Presenter Mac", listOf("h265"), "extend"),
        )
        assertTrue(qsd1 is SessionAdmission.Admitted)

        val rejectedAp = coordinator.requestAirPlayMirror("Intruder iPhone") as SessionAdmission.Rejected
        assertEquals("BUSY_LOCKED", rejectedAp.code)
        assertEquals("Presenter Mac", rejectedAp.currentCaster)

        val rejectedQsd = coordinator.requestQsdSession(
            IncomingQsdSession("mac-2", "Second Mac", listOf("h264"), "mirror"),
        ) as SessionAdmission.Rejected
        assertEquals("BUSY_LOCKED", rejectedQsd.code)
        assertEquals("Presenter Mac", rejectedQsd.currentCaster)

        assertEquals(CastState.CASTING_QSD, coordinator.state.value.state)
        assertEquals("Presenter Mac", coordinator.state.value.activeCaster)
        assertTrue(sink.events.isEmpty())
    }

    @Test
    fun `triggers dynamic mDNS re-advertisement whenever resolved broadcast name changes`() = runTest {
        val advertiser = RecordingAdvertiser()
        val initial = QuickScreenConfig(room = RoomConfig(roomName = "301 会议室"))
        val coordinator = CastSessionCoordinator(
            initialConfig = initial,
            scope = this,
            mdnsAdvertiser = advertiser,
        )

        // Initial publish on start/init
        assertEquals(1, advertiser.publications.size)
        assertEquals("301 会议室", advertiser.publications.last().broadcastName)
        assertEquals("301 会议室", advertiser.publications.last().txt["room"])
        assertEquals("0", advertiser.publications.last().txt["busy"])

        // Unrelated display change does not spam redundant name change, while room name change DOES re-advertise
        coordinator.onConfigUpdated(
            initial.copy(room = initial.room.copy(roomName = "302 观澜会议室")),
        )
        assertEquals("302 观澜会议室", advertiser.publications.last().broadcastName)
        assertEquals("302 观澜会议室", advertiser.publications.last().txt["room"])

        // Custom broadcast name override triggers re-advertisement
        coordinator.onConfigUpdated(
            initial.copy(
                room = initial.room.copy(
                    roomName = "302 观澜会议室",
                    customBroadcastName = "Boardroom-VIP",
                ),
            ),
        )
        assertEquals("Boardroom-VIP", advertiser.publications.last().broadcastName)
    }

    @Test
    fun `drives external QSD lifecycle with negotiated stream fields and ignores stale session callbacks`() = runTest {
        val sink = RecordingSink()
        val coordinator = CastSessionCoordinator(
            initialConfig = QuickScreenConfig(),
            scope = this,
            engineSink = sink,
        )

        // Start external QSD session 1
        assertTrue(
            coordinator.onExternalQsdStarted(
                sessionId = "qsd-1",
                clientName = "Alice's Mac",
                codec = "h264",
                mode = "mirror",
                width = 1920,
                height = 1080,
                fps = 60,
                audioEnabled = false,
            ),
        )
        val snap1 = coordinator.state.value
        assertEquals(CastState.CASTING_QSD, snap1.state)
        assertEquals("qsd-1", snap1.sessionId)
        assertEquals("Alice's Mac", snap1.activeCaster)
        assertEquals("h264", snap1.videoCodec)
        assertEquals(1920, snap1.videoWidth)
        assertEquals(1080, snap1.videoHeight)
        assertEquals(1920, snap1.width)
        assertEquals(1080, snap1.height)
        assertEquals(60, snap1.fps)
        assertFalse(snap1.audioEnabled)

        // Mode switch & audio toggle for active session succeed
        assertTrue(coordinator.onExternalQsdModeSwitched("qsd-1", "app_window", 1440, 900, 30))
        assertEquals("app_window", coordinator.state.value.activeMode)
        assertEquals(1440, coordinator.state.value.videoWidth)
        assertEquals(900, coordinator.state.value.videoHeight)
        assertEquals(30, coordinator.state.value.fps)

        assertTrue(coordinator.onExternalQsdAudioChanged("qsd-1", true))
        assertTrue(coordinator.state.value.audioEnabled)

        // Grace started & resumed
        assertTrue(coordinator.onExternalQsdGraceStarted("qsd-1", 12))
        assertEquals(CastState.RECONNECT_GRACE, coordinator.state.value.state)
        assertEquals(12, coordinator.state.value.graceRemainingSec)

        assertTrue(coordinator.onExternalQsdResumed("qsd-1"))
        assertEquals(CastState.CASTING_QSD, coordinator.state.value.state)
        assertEquals(0, coordinator.state.value.graceRemainingSec)

        // Preempted by newer session qsd-2
        assertTrue(
            coordinator.onExternalQsdStarted(
                sessionId = "qsd-2",
                clientName = "Bob's Mac",
                codec = "h265",
                mode = "extend",
                width = 2560,
                height = 1440,
                fps = 60,
                audioEnabled = true,
            ),
        )
        assertEquals("qsd-2", coordinator.state.value.sessionId)
        assertEquals("h265", coordinator.state.value.videoCodec)

        // Stale callbacks from qsd-1 MUST be ignored and must not touch qsd-2
        assertFalse(coordinator.onExternalQsdModeSwitched("qsd-1", "mirror", 1280, 720, 30))
        assertFalse(coordinator.onExternalQsdAudioChanged("qsd-1", false))
        assertFalse(coordinator.onExternalQsdGraceStarted("qsd-1", 10))
        assertFalse(coordinator.onExternalQsdResumed("qsd-1"))
        assertFalse(coordinator.onExternalQsdEnded("qsd-1", "stale_close"))

        assertEquals(CastState.CASTING_QSD, coordinator.state.value.state)
        assertEquals("qsd-2", coordinator.state.value.sessionId)
        assertEquals("Bob's Mac", coordinator.state.value.activeCaster)
        assertTrue(coordinator.state.value.audioEnabled)

        // Matching end transitions cleanly back to IDLE
        assertTrue(coordinator.onExternalQsdEnded("qsd-2", "client_bye"))
        assertEquals(CastState.IDLE, coordinator.state.value.state)
        assertNull(coordinator.state.value.sessionId)
        assertTrue(sink.events.contains("ended:qsd-2:client_bye"))
    }

    @Test
    fun `tracks EngineHealth across QSD and AirPlay engines`() = runTest {
        val coordinator = CastSessionCoordinator(
            initialConfig = QuickScreenConfig(),
            scope = this,
        )

        assertFalse(coordinator.state.value.engineHealth.qsdListening)
        assertFalse(coordinator.state.value.engineHealth.airplayMdnsPublished)

        coordinator.updateEngineHealth {
            it.copy(
                qsdLoaded = true,
                qsdListening = true,
                qsdPort = 9872,
                airplayLoaded = true,
                airplayListening = true,
                airplayMdnsPublished = true,
            )
        }

        val health = coordinator.state.value.engineHealth
        assertTrue(health.qsdLoaded)
        assertTrue(health.qsdListening)
        assertEquals(9872, health.qsdPort)
        assertTrue(health.airplayLoaded)
        assertTrue(health.airplayListening)
        assertTrue(health.airplayMdnsPublished)
        assertEquals(health, coordinator.engineHealth.value)
    }

    @Test
    fun `maintains single source of truth for static and rotating dynamic PIN with listener notifications`() = runTest {
        val pins = ArrayDeque(listOf("1122", "3344", "5566"))
        val sink = RecordingSink()
        val observedPolicies = mutableListOf<Pair<String?, String>>()
        val coordinator = CastSessionCoordinator(
            initialConfig = QuickScreenConfig(
                security = SecurityConfig(
                    castPinEnabled = true,
                    castPinMode = "dynamic",
                    preemptionPolicy = "last_wins",
                ),
            ),
            scope = this,
            engineSink = sink,
            dynamicPinGenerator = { pins.removeFirst() },
        )
        coordinator.addPolicyListener { pin, policy ->
            observedPolicies += pin to policy
        }

        // Initial dynamic PIN generated
        assertEquals("1122", coordinator.currentRequiredPin())
        assertEquals("1122", coordinator.state.value.activePin)

        // Rotating dynamic PIN notifies listeners and updates snapshot
        assertEquals("3344", coordinator.rotateDynamicPin())
        assertEquals("3344", coordinator.currentRequiredPin())
        assertEquals("3344", coordinator.state.value.activePin)
        assertEquals("3344" to "last_wins", observedPolicies.last())
        assertTrue(sink.events.contains("policy:3344:last_wins"))

        // Switching to static mode uses static PIN and notifies listeners
        coordinator.onConfigUpdated(
            QuickScreenConfig(
                security = SecurityConfig(
                    castPinEnabled = true,
                    castPinMode = "static",
                    castPinStatic = "7788",
                    preemptionPolicy = "first_locked",
                ),
            ),
        )
        assertEquals("7788", coordinator.currentRequiredPin())
        assertEquals("7788" to "first_locked", observedPolicies.last())

        // Disabling PIN returns null and notifies listeners
        coordinator.onConfigUpdated(
            QuickScreenConfig(
                security = SecurityConfig(
                    castPinEnabled = false,
                    preemptionPolicy = "first_locked",
                ),
            ),
        )
        assertNull(coordinator.currentRequiredPin())
        assertNull(coordinator.state.value.activePin)
        assertEquals(null to "first_locked", observedPolicies.last())
    }

    @Test
    fun `notifies onExternalBusyChanged across AirPlay lifecycle and blocks locked external QSD without stopping AirPlay`() = runTest {
        val sink = RecordingSink()
        val coordinator = CastSessionCoordinator(
            initialConfig = QuickScreenConfig(security = SecurityConfig(preemptionPolicy = "first_locked")),
            scope = this,
            engineSink = sink,
        )

        val ap = coordinator.requestAirPlayMirror("Alice's iPhone") as SessionAdmission.Admitted
        assertEquals(listOf("external_busy:Alice's iPhone"), sink.events)

        // Competing external QSD under first_locked returns false and does NOT stop AirPlay or clear busy
        assertFalse(
            coordinator.onExternalQsdStarted("qsd-bob", "Bob's Mac", "h264", "mirror", 1920, 1080, 60, true),
        )
        assertEquals("Alice's iPhone", coordinator.state.value.activeCaster)
        assertEquals(CastState.CASTING_AP_MIRROR, coordinator.state.value.state)
        assertEquals(listOf("external_busy:Alice's iPhone"), sink.events)

        // Ending AirPlay clears external busy
        assertTrue(coordinator.endSession(ap.sessionId, "client_bye"))
        assertTrue(sink.events.contains("external_busy:none"))

        // Under last_wins, external QSD preempts AirPlay and clears external busy
        coordinator.onConfigUpdated(QuickScreenConfig(security = SecurityConfig(preemptionPolicy = "last_wins")))
        sink.events.clear()
        assertTrue(coordinator.requestAirPlayVideo("Carol's iPad", "https://cdn.example/v.m3u8") is SessionAdmission.Admitted)
        assertEquals(listOf("external_busy:Carol's iPad"), sink.events)

        assertTrue(
            coordinator.onExternalQsdStarted("qsd-dave", "Dave's Mac", "h265", "extend", 1920, 1080, 60, true),
        )
        assertEquals("Dave's Mac", coordinator.state.value.activeCaster)
        assertTrue(sink.events.contains("stop_ap_video:preempted_by_qsd"))
        assertTrue(sink.events.contains("external_busy:none"))
    }

    @Test
    fun `external grace countdown stops at zero without forcing IDLE and cancels cleanly on resume`() = runTest {
        val coordinator = CastSessionCoordinator(initialConfig = QuickScreenConfig(), scope = this)

        assertTrue(coordinator.onExternalQsdStarted("s1", "Alice", "h264", "mirror", 1280, 720, 30, true))
        assertTrue(coordinator.onExternalQsdGraceStarted("s1", 15))

        // At 8s -> remaining 7s, then resume -> cancels timer so advancing past 15s keeps CASTING_QSD
        advanceTimeBy(8_000)
        runCurrent()
        assertEquals(7, coordinator.state.value.graceRemainingSec)
        assertTrue(coordinator.onExternalQsdResumed("s1"))
        assertEquals(CastState.CASTING_QSD, coordinator.state.value.state)
        assertEquals(0, coordinator.state.value.graceRemainingSec)

        advanceTimeBy(20_000)
        runCurrent()
        assertEquals(CastState.CASTING_QSD, coordinator.state.value.state)

        // Drop again and let countdown reach 0 -> stays RECONNECT_GRACE until Rust calls onExternalQsdEnded
        assertTrue(coordinator.onExternalQsdGraceStarted("s1", 15))
        advanceTimeBy(16_000)
        runCurrent()
        assertEquals(CastState.RECONNECT_GRACE, coordinator.state.value.state)
        assertEquals(0, coordinator.state.value.graceRemainingSec)

        assertTrue(coordinator.onExternalQsdEnded("s1", "grace_timeout"))
        assertEquals(CastState.IDLE, coordinator.state.value.state)
    }

    @Test
    fun `rotates dynamic PIN once per terminated session across preemption timeout and endSession`() = runTest {
        val pins = ArrayDeque(listOf("1001", "2002", "3003", "4004", "5005"))
        val sink = RecordingSink()
        val coordinator = CastSessionCoordinator(
            initialConfig = QuickScreenConfig(
                security = SecurityConfig(
                    castPinEnabled = true,
                    castPinMode = "dynamic",
                    preemptionPolicy = "last_wins",
                ),
            ),
            scope = this,
            engineSink = sink,
            dynamicPinGenerator = { pins.removeFirst() },
        )

        assertEquals("1001", coordinator.currentRequiredPin())

        // 1. Preemption rotates PIN once for displaced session (1001 -> 2002)
        assertTrue(coordinator.onExternalQsdStarted("sess-1", "Alice", "h264", "mirror", 1280, 720, 30, true))
        assertTrue(coordinator.onExternalQsdStarted("sess-2", "Bob", "h264", "mirror", 1280, 720, 30, true))
        assertEquals("2002", coordinator.currentRequiredPin())
        assertEquals("2002", coordinator.state.value.activePin)
        assertTrue(sink.events.contains("policy:2002:last_wins"))
        // Late end for sess-1 does not rotate again
        assertFalse(coordinator.onExternalQsdEnded("sess-1", "preempted"))
        assertEquals("2002", coordinator.currentRequiredPin())

        // 2. Normal endSession rotates once (2002 -> 3003)
        assertTrue(coordinator.endSession("sess-2", "client_bye"))
        assertEquals("3003", coordinator.currentRequiredPin())
        assertFalse(coordinator.endSession("sess-2", "client_bye"))
        assertEquals("3003", coordinator.currentRequiredPin())

        // 3. Grace timeout via onQsdConnectionLost rotates once (3003 -> 4004)
        val challenge = coordinator.requestQsdSession(IncomingQsdSession("mac-3", "Carol")) as SessionAdmission.PinChallenge
        val admitted = coordinator.verifyPin(
            challenge.challengeId,
            PinAuth.computeHmac(challenge.nonce, "3003"),
        ) as SessionAdmission.Admitted
        assertTrue(coordinator.onQsdConnectionLost(admitted.sessionId))
        advanceTimeBy(15_000)
        runCurrent()
        assertEquals(CastState.IDLE, coordinator.state.value.state)
        assertEquals("4004", coordinator.currentRequiredPin())
    }

    @Test
    fun allProtocolsWakeOnceAndDisconnectOnExitOrBlockedLaunch() = runTest {
        val sink = RecordingSink()
        val c = CastSessionCoordinator(QuickScreenConfig(), this, engineSink = sink)
        c.updateAppForeground(false)
        var launches = 0
        val hints = mutableListOf<Boolean>()
        backgroundScope.launch { c.observeCastActivation({ launches++ }, { hints += it }) }
        val sources = listOf<() -> Unit>(
            { c.onExternalQsdStarted("pc", "Office", "h264", "mirror", 1920, 1080, 60, false) },
            { c.requestAirPlayMirror("Phone") },
            { c.requestAirPlayVideo("Phone", "https://example.org/movie.m3u8") },
            { c.requestDlnaVideo("DLNA", "https://example.org/movie.mp4") },
        )
        for ((index, start) in sources.withIndex()) {
            start()
            c.updateAppForeground(false) // duplicate event while starting
            runCurrent()
            assertEquals(index + 1, launches)
            assertTrue(c.state.value.isBusy)
            c.updateAppForeground(true)
            runCurrent()
            advanceTimeBy(15_000)
            assertTrue(c.state.value.isBusy)
            c.updateAppForeground(false)
            runCurrent()
            assertEquals(CastState.IDLE, c.state.value.state)
            assertEquals(index + 1, launches)
        }
        assertTrue(hints.isEmpty())
        for (event in listOf("ended:pc:", "stop_ap_mirror:", "stop_ap_video:", "stop_dlna_video:")) {
            assertEquals(1, sink.events.count { it.startsWith(event) })
        }
        sources.last()()
        advanceTimeBy(2_000)
        assertEquals(listOf(true), hints)
        sources.first()()
        advanceTimeBy(10_500)
        assertEquals("pc", c.state.value.sessionId)
        advanceTimeBy(2_000)
        assertEquals(CastState.IDLE, c.state.value.state)
        assertEquals(false, hints.last())
    }

    @Test
    fun lateRendererNotificationsCannotDismissNextLoadingScreen() = runTest {
        val c = CastSessionCoordinator(QuickScreenConfig(), this)
        val old = c.requestDlnaVideo("TV", "http://example.com/a") as SessionAdmission.Admitted
        val next = c.requestDlnaVideo("TV", "http://example.com/b", old.sessionId) as SessionAdmission.Admitted
        c.markFirstFrameRendered(true, old.mediaGeneration)
        c.markFirstFrameRendered(true) // prior live decoder
        assertFalse(c.state.value.hasFirstFrame)
        c.markFirstFrameRendered(true, next.mediaGeneration)
        assertTrue(c.state.value.hasFirstFrame)
        c.markFirstFrameRendered(false)
        assertTrue(c.state.value.hasFirstFrame)
        c.updateAppForeground(false)
        c.markFirstFrameRendered(true, next.mediaGeneration)
        assertFalse(c.state.value.hasFirstFrame)
    }

    @Test
    fun leavingVisibleReceiverEndsDirectAndNeverResumesStaleFrames() = runTest {
        val sink = RecordingSink()
        val coordinator = CastSessionCoordinator(QuickScreenConfig(), this, engineSink = sink)
        assertTrue(coordinator.onExternalQsdStarted("first", "Laptop", "h264", "mirror", 1920, 1080, 60, true))
        coordinator.markFirstFrameRendered(true)
        coordinator.updateAppForeground(false)
        assertEquals(CastState.IDLE, coordinator.state.value.state)
        assertFalse(coordinator.state.value.hasFirstFrame)
        assertEquals(1, sink.events.count { it.startsWith("ended:first:") })
        coordinator.updateAppForeground(true)
        assertNull(coordinator.state.value.sessionId)
    }

    @Test
    fun `tracks hasFirstFrame and appInForeground across session lifecycle`() = runTest {
        val coordinator = CastSessionCoordinator(initialConfig = QuickScreenConfig(), scope = this)

        assertFalse(coordinator.state.value.hasFirstFrame)
        assertTrue(coordinator.state.value.appInForeground)

        // Marking first frame while IDLE stays false
        coordinator.markFirstFrameRendered(true)
        assertFalse(coordinator.state.value.hasFirstFrame)

        // Background transition preserved across session start
        coordinator.updateAppForeground(false)
        assertFalse(coordinator.state.value.appInForeground)

        assertTrue(coordinator.onExternalQsdStarted("s-fg", "Alice", "h264", "mirror", 1920, 1080, 60, true))
        assertFalse(coordinator.state.value.hasFirstFrame)
        assertFalse(coordinator.state.value.appInForeground)

        coordinator.updateAppForeground(true)
        coordinator.markFirstFrameRendered(true)
        assertTrue(coordinator.state.value.appInForeground)
        assertTrue(coordinator.state.value.hasFirstFrame)

        // New session resets hasFirstFrame
        assertTrue(coordinator.onExternalQsdStarted("s-next", "Bob", "h264", "mirror", 1920, 1080, 60, true))
        assertFalse(coordinator.state.value.hasFirstFrame)
        assertTrue(coordinator.state.value.appInForeground)
    }

    @Test
    fun `updates AirPlay mirror codec and dimensions for active mirror session only`() = runTest {
        val coordinator = CastSessionCoordinator(initialConfig = QuickScreenConfig(), scope = this)

        val admitted = coordinator.requestAirPlayMirror("Danny's iPhone 16 Pro") as SessionAdmission.Admitted
        assertEquals(CastState.CASTING_AP_MIRROR, coordinator.state.value.state)
        assertEquals("h264", coordinator.state.value.videoCodec)
        assertEquals("h264", admitted.selectedCodec)

        assertTrue(coordinator.updateAirPlayMirrorFormat(admitted.sessionId, "h265", 1179, 2556))
        val snap = coordinator.state.value
        assertEquals("h265", snap.videoCodec)
        assertEquals(1179, snap.width)
        assertEquals(2556, snap.height)
        assertEquals(1179, snap.videoWidth)
        assertEquals(2556, snap.videoHeight)

        // Zero dimensions preserve existing width/height while updating codec if needed
        assertTrue(coordinator.updateAirPlayMirrorFormat(admitted.sessionId, "h264", 0, 0))
        assertEquals("h264", coordinator.state.value.videoCodec)
        assertEquals(1179, coordinator.state.value.videoWidth)
        assertEquals(2556, coordinator.state.value.videoHeight)

        // Wrong sessionId is rejected without mutating state
        assertFalse(coordinator.updateAirPlayMirrorFormat("stale-session", "h265", 1920, 1080))
        assertEquals("h264", coordinator.state.value.videoCodec)
        assertEquals(1179, coordinator.state.value.videoWidth)
    }

    @Test
    fun `requestDlnaVideo supports same-session updates, first_locked rejection, and stop callback`() = runTest {
        val sink = RecordingSink()
        val coordinator = CastSessionCoordinator(
            initialConfig = QuickScreenConfig(
                security = SecurityConfig(preemptionPolicy = "first_locked"),
            ),
            scope = this,
            engineSink = sink,
        )

        val first = coordinator.requestDlnaVideo(
            deviceName = "爱奇艺 App",
            mediaUrl = "https://cdn.example/ep1.m3u8?token=abc&sig=123",
        ) as SessionAdmission.Admitted
        assertEquals(CastState.CASTING_AP_VIDEO, coordinator.state.value.state)
        assertEquals("dlna_video", coordinator.state.value.activeMode)
        assertEquals("https://cdn.example/ep1.m3u8?token=abc&sig=123", coordinator.state.value.activeMediaUrl)
        assertEquals("爱奇艺 App", coordinator.state.value.activeCaster)

        // Same-session update succeeds under first_locked without self-preemption
        val updated = coordinator.requestDlnaVideo(
            deviceName = "爱奇艺 App",
            mediaUrl = "https://cdn.example/ep2.m3u8",
            existingSessionId = first.sessionId,
        ) as SessionAdmission.Admitted
        assertEquals(first.sessionId, updated.sessionId)
        assertEquals("https://cdn.example/ep2.m3u8", coordinator.state.value.activeMediaUrl)
        assertFalse(sink.events.any { it.startsWith("stop_dlna_video:") })

        // Competing DLNA caller (no existingSessionId) rejected under first_locked
        val rejected = coordinator.requestDlnaVideo(
            deviceName = "腾讯视频 App",
            mediaUrl = "https://cdn.example/other.mp4",
        ) as SessionAdmission.Rejected
        assertEquals("BUSY_LOCKED", rejected.code)
        assertEquals("爱奇艺 App", rejected.currentCaster)
        assertEquals("https://cdn.example/ep2.m3u8", coordinator.state.value.activeMediaUrl)

        // forceDisconnect notifies onStopDlnaVideo (not onStopAirPlayVideo) and clears external busy
        assertTrue(coordinator.forceDisconnect())
        assertEquals(CastState.IDLE, coordinator.state.value.state)
        assertTrue(sink.events.contains("stop_dlna_video:force_disconnect"))
        assertFalse(sink.events.any { it.startsWith("stop_ap_video:") })
        assertTrue(sink.events.contains("external_busy:none"))
    }

    @Test
    fun `actual output retains orientation separately from decoder limit`() = runTest {
        val advertiser = RecordingAdvertiser()
        val c = CastSessionCoordinator(initialConfig = QuickScreenConfig(), scope = this,
            mdnsAdvertiser = advertiser, maxResolution = "3840x2160@60")
        c.updateDisplayPixels(1600, 2560, 75)
        assertEquals("1600x2560@75", advertiser.publications.last().txt["display_px"])
        assertEquals("3840x2160@60", c.maxResolution())
        val count = advertiser.publications.size
        c.updateDisplayPixels(1600, 2560, 75)
        assertEquals(count, advertiser.publications.size)
    }

    @Test
    fun `publishes initial maxResolution in mDNS TXT max_res`() = runTest {
        val advertiser = RecordingAdvertiser()
        val coordinator = CastSessionCoordinator(
            initialConfig = QuickScreenConfig(),
            scope = this,
            mdnsAdvertiser = advertiser,
            maxResolution = "1920x1080@60",
        )

        assertEquals("1920x1080@60", coordinator.maxResolution())
        assertEquals(1, advertiser.publications.size)
        assertEquals("1920x1080@60", advertiser.publications.last().txt["max_res"])
    }

    @Test
    fun `updateMaxResolution republishes mDNS TXT on changes and is idempotent on unchanged values`() = runTest {
        val advertiser = RecordingAdvertiser()
        val coordinator = CastSessionCoordinator(
            initialConfig = QuickScreenConfig(),
            scope = this,
            mdnsAdvertiser = advertiser,
            maxResolution = "1920x1080@60",
        )
        assertEquals(1, advertiser.publications.size)
        assertEquals("1920x1080@60", advertiser.publications.last().txt["max_res"])

        // Upgrade to 4K@60 -> triggers publish
        coordinator.updateMaxResolution(3840, 2160, 60)
        assertEquals("3840x2160@60", coordinator.maxResolution())
        assertEquals(2, advertiser.publications.size)
        assertEquals("3840x2160@60", advertiser.publications.last().txt["max_res"])

        // Same value again (both overloads and swapped portrait ordering) -> idempotent, no extra publish
        coordinator.updateMaxResolution(3840, 2160, 60)
        coordinator.updateMaxResolution(2160, 3840, 60)
        coordinator.updateMaxResolution(" 3840x2160@60 ")
        assertEquals(2, advertiser.publications.size)

        // Downgrade to 1080p@60 -> triggers publish
        coordinator.updateMaxResolution(1920, 1080, 60)
        assertEquals("1920x1080@60", coordinator.maxResolution())
        assertEquals(3, advertiser.publications.size)
        assertEquals("1920x1080@60", advertiser.publications.last().txt["max_res"])

        // Same value again -> idempotent
        coordinator.updateMaxResolution(1920, 1080, 60)
        assertEquals(3, advertiser.publications.size)

        // Invalid / blank inputs are ignored
        coordinator.updateMaxResolution(0, 1080, 60)
        coordinator.updateMaxResolution(1920, -1, 60)
        coordinator.updateMaxResolution("   ")
        assertEquals("1920x1080@60", coordinator.maxResolution())
        assertEquals(3, advertiser.publications.size)
    }

    @Test
    fun `requestAirPlayMirror atomically populates videoCodec and dimensions`() = runTest {
        val coordinator = CastSessionCoordinator(initialConfig = QuickScreenConfig(), scope = this)

        val admitted = coordinator.requestAirPlayMirror(
            deviceName = "Danny's iPhone 16 Pro",
            codec = "h265",
            width = 886,
            height = 1920,
        ) as SessionAdmission.Admitted

        assertEquals("h265", admitted.selectedCodec)
        val snap = coordinator.state.value
        assertEquals(CastState.CASTING_AP_MIRROR, snap.state)
        assertEquals("Danny's iPhone 16 Pro", snap.activeCaster)
        assertEquals("h265", snap.videoCodec)
        assertEquals(886, snap.width)
        assertEquals(1920, snap.height)
        assertEquals(886, snap.videoWidth)
        assertEquals(1920, snap.videoHeight)
        assertFalse(snap.hasFirstFrame)
    }

    @Test
    fun `endSession rejects stale mediaGeneration after episode switch or preemption`() = runTest {
        val coordinator = CastSessionCoordinator(
            initialConfig = QuickScreenConfig(
                security = SecurityConfig(preemptionPolicy = "last_wins"),
            ),
            scope = this,
        )

        val ep1 = coordinator.requestDlnaVideo(
            deviceName = "爱奇艺 App",
            mediaUrl = "https://cdn.example/ep1.m3u8",
        ) as SessionAdmission.Admitted
        val gen1 = coordinator.state.value.mediaGeneration
        assertTrue(gen1 > 0L)
        assertEquals(gen1, ep1.mediaGeneration)

        // Same-session episode switch increments mediaGeneration while keeping sessionId
        val ep2 = coordinator.requestDlnaVideo(
            deviceName = "爱奇艺 App",
            mediaUrl = "https://cdn.example/ep2.m3u8",
            existingSessionId = ep1.sessionId,
        ) as SessionAdmission.Admitted
        val gen2 = coordinator.state.value.mediaGeneration
        assertEquals(ep1.sessionId, ep2.sessionId)
        assertTrue(gen2 > gen1)
        assertEquals(gen2, ep2.mediaGeneration)

        // Stale endSession from ep1 player must NOT terminate ep2!
        assertFalse(coordinator.endSession(ep1.sessionId, "player_exit", expectedMediaGeneration = gen1))
        assertEquals(CastState.CASTING_AP_VIDEO, coordinator.state.value.state)
        assertEquals("https://cdn.example/ep2.m3u8", coordinator.state.value.activeMediaUrl)

        // Preemption by AirPlay Video allocates new sessionId and mediaGeneration
        val ap = coordinator.requestAirPlayVideo("Danny's iPhone", "https://cdn.apple.example/video.m3u8") as SessionAdmission.Admitted
        val gen3 = coordinator.state.value.mediaGeneration
        assertTrue(gen3 > gen2)

        // Stale endSession from ep2 fails
        assertFalse(coordinator.endSession(ep2.sessionId, "player_exit", expectedMediaGeneration = gen2))
        assertEquals(ap.sessionId, coordinator.state.value.sessionId)

        // Exact matching (sessionId, mediaGeneration) ends session cleanly
        assertTrue(coordinator.endSession(ap.sessionId, "player_error:ERROR_CODE_DECODING_FAILED", expectedMediaGeneration = gen3))
        assertEquals(CastState.IDLE, coordinator.state.value.state)
    }

    @Test
    fun `updateCodecCapabilities publishes codec_caps in mDNS TXT when non-blank and is idempotent`() = runTest {
        val advertiser = RecordingAdvertiser()
        val coordinator = CastSessionCoordinator(
            initialConfig = QuickScreenConfig(),
            scope = this,
            mdnsAdvertiser = advertiser,
            maxResolution = "1920x1080@60",
        )

        assertEquals("", coordinator.codecCapabilities())
        assertEquals(1, advertiser.publications.size)
        assertNull(advertiser.publications.last().txt["codec_caps"])

        coordinator.updateCodecCapabilities("h265:1920x1080@60,h264:3840x2160@60")
        assertEquals("h265:1920x1080@60,h264:3840x2160@60", coordinator.codecCapabilities())
        assertEquals(2, advertiser.publications.size)
        assertEquals("h265:1920x1080@60,h264:3840x2160@60", advertiser.publications.last().txt["codec_caps"])

        // Idempotent repeat does not re-publish
        coordinator.updateCodecCapabilities("  h265:1920x1080@60,h264:3840x2160@60  ")
        assertEquals(2, advertiser.publications.size)

        // Clearing removes codec_caps from TXT
        coordinator.updateCodecCapabilities("")
        assertEquals("", coordinator.codecCapabilities())
        assertEquals(3, advertiser.publications.size)
        assertNull(advertiser.publications.last().txt["codec_caps"])
    }

    @Test
    fun `updateSupportedCodecs normalizes updates mDNS codecs TXT and restricts QSD codec selection`() = runTest {
        val advertiser = RecordingAdvertiser()
        val coordinator = CastSessionCoordinator(
            initialConfig = QuickScreenConfig(),
            scope = this,
            mdnsAdvertiser = advertiser,
            supportedCodecs = listOf("h265", "h264"),
        )

        assertEquals(listOf("h265", "h264"), coordinator.supportedCodecsList())
        assertEquals(1, advertiser.publications.size)
        assertEquals("h265,h264", advertiser.publications.last().txt["codecs"])

        // Update to AVC-only -> republishes mDNS TXT codecs=h264
        coordinator.updateSupportedCodecs(listOf(" H264 ", "h264", ""))
        assertEquals(listOf("h264"), coordinator.supportedCodecsList())
        assertEquals(2, advertiser.publications.size)
        assertEquals("h264", advertiser.publications.last().txt["codecs"])

        // Idempotent & empty updates do not re-publish
        coordinator.updateSupportedCodecs(listOf("h264"))
        coordinator.updateSupportedCodecs(emptyList())
        coordinator.updateSupportedCodecs(listOf("   "))
        assertEquals(listOf("h264"), coordinator.supportedCodecsList())
        assertEquals(2, advertiser.publications.size)

        // QSD session offered [h265, h264] must select h264 when TV only supports [h264]
        val avcAdmitted = coordinator.requestQsdSession(
            IncomingQsdSession(
                clientId = "mac-avc",
                clientName = "MacBook Pro",
                supportedCodecs = listOf("h265", "h264"),
            ),
        ) as SessionAdmission.Admitted
        assertEquals("h264", avcAdmitted.selectedCodec)
        coordinator.endSession(avcAdmitted.sessionId)

        // Update to HEVC-only -> republishes mDNS TXT codecs=h265 and selects h265
        coordinator.updateSupportedCodecs(listOf("h265"))
        assertEquals(listOf("h265"), coordinator.supportedCodecsList())
        assertEquals("h265", advertiser.publications.last().txt["codecs"])
        val hevcAdmitted = coordinator.requestQsdSession(
            IncomingQsdSession(
                clientId = "mac-hevc",
                clientName = "Mac Studio",
                supportedCodecs = listOf("h265", "h264"),
            ),
        ) as SessionAdmission.Admitted
        assertEquals("h265", hevcAdmitted.selectedCodec)
    }
}
