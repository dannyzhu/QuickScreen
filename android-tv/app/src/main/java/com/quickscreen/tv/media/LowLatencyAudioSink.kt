package com.quickscreen.tv.media

import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.media.PlaybackParams
import android.os.Build
import kotlin.math.abs

internal enum class LipSyncDecision {
    DROP_LAGGING_AUDIO,
    PLAY_DIRECT,
    PREPEND_SILENCE_FOR_EARLY_AUDIO,
}

internal fun evaluateLipSyncDecision(audioPtsMs: Long, videoPtsMs: Long): LipSyncDecision {
    if (videoPtsMs <= 0L || audioPtsMs <= 0L) {
        return LipSyncDecision.PLAY_DIRECT
    }
    val driftMs = audioPtsMs - videoPtsMs
    // Only apply lip-sync correction when A/V share a close session clock (< 2s apart).
    // Large offsets (> 2s) indicate independent clocks (e.g. audio-only or unsynced source)
    // and must NEVER cause permanent audio drops!
    if (driftMs < -40L && driftMs > -2_000L) {
        return LipSyncDecision.DROP_LAGGING_AUDIO
    }
    if (driftMs > 40L && abs(driftMs) < 500L) {
        return LipSyncDecision.PREPEND_SILENCE_FOR_EARLY_AUDIO
    }
    return LipSyncDecision.PLAY_DIRECT
}

/**
 * Low-latency 16-bit Stereo PCM audio sink shared by AirPlay RAOP (44.1kHz) and QuickScreen Direct (48kHz).
 * RAOP keeps its legacy lip-sync. Direct writes continuously and is the timing master.
 */
class LowLatencyAudioSink(
    defaultSampleRateHz: Int = 48_000,
    private val videoPtsMsProvider: () -> Long = { 0L },
) {
    private val lock = Any()
    private var track: PcmOutput? = null
    internal var outputFactory: (Int) -> PcmOutput = { createOutput(it, lowLatency = true) }
    internal var fallbackFactory: (Int) -> PcmOutput = { createOutput(it, lowLatency = false) }
    @Volatile internal var direct: DirectAudioStream? = null
        private set
    private var currentSampleRateHz: Int = defaultSampleRateHz
    private var silenceChunk = ByteArray(defaultSampleRateHz / 100 * 4) // 10ms stereo 16-bit PCM

    internal val isStarted: Boolean
        get() = synchronized(lock) { track != null }

    @Volatile
    internal var startInvocationCountForTest: Int = 0

    fun start(sampleRateHz: Int = currentSampleRateHz) = synchronized(lock) {
        startLocked(sampleRateHz, null)
    }

    internal fun startDirect(session: String) = synchronized(lock) {
        startLocked(48_000, session)
    }

    internal fun stopDirect() = synchronized(lock) {
        if (direct != null) stopLocked()
    }

    internal fun directPositionMs(): Long? = direct?.positionMs()

    private fun startLocked(sampleRateHz: Int, session: String?) {
        startInvocationCountForTest += 1
        if (track != null && currentSampleRateHz == sampleRateHz && session == direct?.session) return
        stopLocked()
        currentSampleRateHz = sampleRateHz
        silenceChunk = ByteArray(sampleRateHz / 100 * 4)

        var fallback = false
        val output = try {
            outputFactory(sampleRateHz)
        } catch (failure: RuntimeException) {
            if (session == null) throw failure
            fallback = true
            fallbackFactory(sampleRateHz)
        }
        track = output
        if (session != null) direct = DirectAudioStream(session, output, fallback)
    }

    private fun createOutput(sampleRateHz: Int, lowLatency: Boolean): PcmOutput {
        val minBuf = AudioTrack.getMinBufferSize(
            sampleRateHz,
            AudioFormat.CHANNEL_OUT_STEREO,
            AudioFormat.ENCODING_PCM_16BIT,
        )
        val builder = AudioTrack.Builder()
            .setAudioAttributes(
                AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_MEDIA)
                    .setContentType(AudioAttributes.CONTENT_TYPE_MOVIE)
                    .build(),
            )
            .setAudioFormat(
                AudioFormat.Builder()
                    .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                    .setSampleRate(sampleRateHz)
                    .setChannelMask(AudioFormat.CHANNEL_OUT_STEREO)
                    .build(),
            )
            .setTransferMode(AudioTrack.MODE_STREAM)
            .setBufferSizeInBytes(maxOf(minBuf, silenceChunk.size * 4))

        if (lowLatency && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            builder.setPerformanceMode(AudioTrack.PERFORMANCE_MODE_LOW_LATENCY)
        }

        val audio = builder.build()
        try {
            audio.play()
            check(audio.playState == AudioTrack.PLAYSTATE_PLAYING)
        } catch (failure: RuntimeException) {
            audio.release()
            throw failure
        }
        return object : PcmOutput {
            override val playbackHead get() = audio.playbackHeadPosition
            override val underruns get() = audio.underrunCount
            override fun setSpeed(speed: Float): Boolean = runCatching {
                // Request time stretching, never a pitch-changing sample-rate
                // adjustment or Android's mute-on-unsupported fallback.
                val params = PlaybackParams().allowDefaults().setPitch(1f).setSpeed(speed)
                if (speed != 1f) params.setAudioFallbackMode(PlaybackParams.AUDIO_FALLBACK_MODE_FAIL)
                audio.playbackParams = params
                val actual = audio.playbackParams
                abs(actual.speed - speed) < 0.005f && abs(actual.pitch - 1f) < 0.005f
            }.getOrDefault(false)
            override fun write(data: ByteArray, offset: Int, size: Int, blocking: Boolean) =
                audio.write(data, offset, size, if (blocking) AudioTrack.WRITE_BLOCKING else AudioTrack.WRITE_NON_BLOCKING)
            override fun volume(mute: Boolean) { audio.setVolume(if (mute) 0f else 1f) }
            override fun flush() { audio.pause(); audio.flush(); audio.play() }
            override fun stop() {
                runCatching { audio.pause() }
                runCatching { audio.flush() }
                runCatching { audio.release() }
            }
        }
    }

    fun writePcm(pcm16Stereo: ByteArray, audioPtsMs: Long = 0L) {
        val activeTrack = synchronized(lock) { if (direct == null) track else null } ?: return
        val videoPts = videoPtsMsProvider()
        when (evaluateLipSyncDecision(audioPtsMs, videoPts)) {
            LipSyncDecision.DROP_LAGGING_AUDIO -> return
            LipSyncDecision.PREPEND_SILENCE_FOR_EARLY_AUDIO -> {
                activeTrack.write(silenceChunk, 0, silenceChunk.size, false)
            }
            LipSyncDecision.PLAY_DIRECT -> Unit
        }
        activeTrack.write(pcm16Stereo, 0, pcm16Stereo.size, true)
    }

    fun flush() = synchronized(lock) {
        if (direct == null) runCatching { track?.flush() }
        Unit
    }

    fun setMuted(muted: Boolean) = synchronized(lock) {
        track?.volume(muted)
        direct?.muted = muted
    }

    fun stop() = synchronized(lock) {
        stopLocked()
    }

    private fun stopLocked() {
        direct?.close()
        direct = null
        track?.stop()
        track = null
    }
}
