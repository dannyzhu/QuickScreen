package com.quickscreen.tv.airplay

import androidx.media3.common.Format
import androidx.media3.common.MimeTypes

// Media3 1.5 converts MP4 vpcC into a WebM CodecPrivate record. The affected MTK
// decoders read that record as a frame at startup (OMX) or after a resize (C2).
// VP9 keyframes already contain the stream configuration. Never strip opaque CSD.
internal fun isMtkVp9PrivateData(codec: String, secure: Boolean, data: List<ByteArray>): Boolean {
    if (secure || !(codec.equals("OMX.MTK.VIDEO.DECODER.VP9", true) ||
            codec.equals("c2.mtk.vp9.decoder", true))) return false
    val bytes = data.singleOrNull() ?: return false
    return bytes.size == 12 && (0..3).all { n ->
        bytes[3 * n].toInt() == n + 1 && bytes[3 * n + 1].toInt() == 1
    }
}

@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
internal fun Format.forVp9Decoder(codec: String, secure: Boolean): Format =
    if (sampleMimeType == MimeTypes.VIDEO_VP9 && drmInitData == null &&
        isMtkVp9PrivateData(codec, secure, initializationData)
    ) buildUpon().setInitializationData(null).build() else this

// The level can change on an adaptive switch. A profile, bit-depth or chroma
// change needs fresh configuration even if the decoder advertises adaptation.
internal fun sameVp9Layout(before: ByteArray?, after: ByteArray?): Boolean =
    before?.size == 12 && after?.size == 12 &&
        before[2] == after[2] && before[8] == after[8] && before[11] == after[11]
