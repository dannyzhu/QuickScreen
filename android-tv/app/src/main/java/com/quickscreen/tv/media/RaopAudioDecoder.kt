package com.quickscreen.tv.media

import android.media.MediaCodec
import android.media.MediaFormat
import android.util.Log
import java.nio.ByteBuffer

/**
 * Decodes AirPlay RAOP audio packets (ct=1 PCM, ct=2 ALAC, ct=4 AAC-LC, ct=8 AAC-ELD)
 * into 44.1kHz 16-bit stereo PCM and writes directly to [LowLatencyAudioSink].
 */
class RaopAudioDecoder(
    private val audioSink: LowLatencyAudioSink,
) {
    private val lock = Any()
    private var codec: MediaCodec? = null
    private var activeCt: Int = -1
    private val bufferInfo = MediaCodec.BufferInfo()

    fun decodeAndPlay(ct: Int, data: ByteArray, ptsMs: Long) {
        if (data.isEmpty()) return
        synchronized(lock) {
            if (ct == CT_PCM) {
                audioSink.start(RAOP_SAMPLE_RATE)
                audioSink.writePcm(data, ptsMs)
                return
            }

            if (activeCt != ct || codec == null) {
                configureLocked(ct)
            }
            val dec = codec ?: return
            audioSink.start(RAOP_SAMPLE_RATE)

            try {
                val inIdx = dec.dequeueInputBuffer(5_000)
                if (inIdx >= 0) {
                    val buf = dec.getInputBuffer(inIdx) ?: return
                    buf.clear()
                    buf.put(data)
                    dec.queueInputBuffer(inIdx, 0, data.size, ptsMs * 1_000L, 0)
                }

                var outIdx = dec.dequeueOutputBuffer(bufferInfo, 2_000)
                while (outIdx >= 0) {
                    val outBuf = dec.getOutputBuffer(outIdx)
                    if (outBuf != null && bufferInfo.size > 0) {
                        val pcm = ByteArray(bufferInfo.size)
                        outBuf.position(bufferInfo.offset)
                        outBuf.limit(bufferInfo.offset + bufferInfo.size)
                        outBuf.get(pcm)
                        audioSink.writePcm(pcm, bufferInfo.presentationTimeUs / 1_000L)
                    }
                    dec.releaseOutputBuffer(outIdx, false)
                    outIdx = dec.dequeueOutputBuffer(bufferInfo, 0)
                }
            } catch (e: Exception) {
                Log.w(TAG, "RAOP audio decode error (ct=$ct): ${e.message}")
                releaseLocked()
            }
        }
    }

    fun flush() = synchronized(lock) {
        codec?.let { runCatching { it.flush() } }
        audioSink.flush()
    }

    fun release() = synchronized(lock) {
        releaseLocked()
    }

    private fun configureLocked(ct: Int) {
        releaseLocked()
        val mime: String
        val csd: ByteArray
        when (ct) {
            CT_AAC_ELD -> {
                mime = MediaFormat.MIMETYPE_AUDIO_AAC
                // MPEG-4 AudioSpecificConfig for AAC-ELD 44100Hz 2ch spf=480
                csd = byteArrayOf(0xF8.toByte(), 0xE8.toByte(), 0x50, 0x00)
            }
            CT_AAC_LC -> {
                mime = MediaFormat.MIMETYPE_AUDIO_AAC
                // MPEG-4 AudioSpecificConfig for AAC-LC 44100Hz 2ch spf=1024
                csd = byteArrayOf(0x12, 0x10)
            }
            CT_ALAC -> {
                mime = "audio/alac"
                // Standard AirPlay RAOP ALAC magic cookie (44100Hz, 16-bit, 2ch, spf=352)
                csd = byteArrayOf(
                    0x00, 0x00, 0x00, 0x24, 0x61, 0x6C, 0x61, 0x63,
                    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x60,
                    0x00, 0x10, 0x28, 0x0A, 0x0E, 0x02, 0x00, 0xFF.toByte(),
                    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
                    0x00, 0x00, 0xAC.toByte(), 0x44,
                )
            }
            else -> {
                Log.w(TAG, "Unsupported RAOP audio ct=$ct")
                return
            }
        }

        try {
            val format = MediaFormat.createAudioFormat(mime, RAOP_SAMPLE_RATE, 2).apply {
                setByteBuffer("csd-0", ByteBuffer.wrap(csd))
                setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 16_384)
            }
            val dec = MediaCodec.createDecoderByType(mime)
            dec.configure(format, null, null, 0)
            dec.start()
            codec = dec
            activeCt = ct
            Log.i(TAG, "RaopAudioDecoder configured for ct=$ct ($mime)")
        } catch (e: Exception) {
            Log.w(TAG, "Failed to configure MediaCodec audio decoder for ct=$ct ($mime): ${e.message}")
            releaseLocked()
        }
    }

    private fun releaseLocked() {
        codec?.let { dec ->
            runCatching { dec.stop() }
            runCatching { dec.release() }
        }
        codec = null
        activeCt = -1
    }

    companion object {
        private const val TAG = "RaopAudioDecoder"
        private const val RAOP_SAMPLE_RATE = 44_100
        const val CT_PCM = 1
        const val CT_ALAC = 2
        const val CT_AAC_LC = 4
        const val CT_AAC_ELD = 8
    }
}
