package com.quickscreen.tv.media

import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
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
 * Performs gentle PTS lip-sync against the active video decoder without muting streams when audio starts late.
 */
class LowLatencyAudioSink(
    defaultSampleRateHz: Int = 48_000,
    private val videoPtsMsProvider: () -> Long = { 0L },
) {
    private val lock = Any()
    private var track: AudioTrack? = null
    private var currentSampleRateHz: Int = defaultSampleRateHz
    private var silenceChunk = ByteArray(defaultSampleRateHz / 100 * 4) // 10ms stereo 16-bit PCM

    internal val isStarted: Boolean
        get() = synchronized(lock) { track != null }

    @Volatile
    internal var startInvocationCountForTest: Int = 0

    fun start(sampleRateHz: Int = currentSampleRateHz) = synchronized(lock) {
        startInvocationCountForTest += 1
        if (track != null && currentSampleRateHz == sampleRateHz) return@synchronized
        stopLocked()
        currentSampleRateHz = sampleRateHz
        silenceChunk = ByteArray(sampleRateHz / 100 * 4)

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

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            builder.setPerformanceMode(AudioTrack.PERFORMANCE_MODE_LOW_LATENCY)
        }

        track = builder.build().also { it.play() }
    }

    fun writePcm(pcm16Stereo: ByteArray, audioPtsMs: Long = 0L) {
        val activeTrack = synchronized(lock) { track } ?: return
        val videoPts = videoPtsMsProvider()
        when (evaluateLipSyncDecision(audioPtsMs, videoPts)) {
            LipSyncDecision.DROP_LAGGING_AUDIO -> return
            LipSyncDecision.PREPEND_SILENCE_FOR_EARLY_AUDIO -> {
                activeTrack.write(silenceChunk, 0, silenceChunk.size, AudioTrack.WRITE_NON_BLOCKING)
            }
            LipSyncDecision.PLAY_DIRECT -> Unit
        }
        activeTrack.write(pcm16Stereo, 0, pcm16Stereo.size, AudioTrack.WRITE_BLOCKING)
    }

    fun flush() = synchronized(lock) {
        track?.let { t ->
            runCatching {
                t.pause()
                t.flush()
                t.play()
            }
        }
    }

    fun setMuted(muted: Boolean) = synchronized(lock) {
        track?.setVolume(if (muted) 0f else 1f)
    }

    fun stop() = synchronized(lock) {
        stopLocked()
    }

    private fun stopLocked() {
        track?.let { t ->
            runCatching { t.pause() }
            runCatching { t.flush() }
            runCatching { t.release() }
        }
        track = null
    }
}
