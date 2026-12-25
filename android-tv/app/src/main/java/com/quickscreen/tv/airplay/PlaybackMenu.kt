@file:androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)

package com.quickscreen.tv.airplay

import android.view.KeyEvent
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.media3.common.C
import androidx.media3.common.MimeTypes
import androidx.media3.common.Player

internal val playbackSpeeds = listOf(1f, 1.25f, 1.5f, 1.75f, 2f)
internal fun speedLabel(speed: Float) = speed.toString().removeSuffix(".0") + "×"

internal fun manualQualityStatus(requested: Int, displayed: Int): String =
    if (requested == displayed) "手动 ${requested}p" else "正在切换至 ${requested}p"

internal fun qualityChoices(
    tracks: List<VideoVariant>, limits: VideoLimits, strictAvc: Boolean, currentMime: String?,
): List<VideoVariant> = tracks.filter { limits.allows(it) && (!strictAvc || it.mime == MimeTypes.VIDEO_H264) }
    .groupBy { it.width to it.height }.values.mapNotNull { group ->
        // Prefer staying on the active decoder when the requested quality is equivalent.
        val best = limits.choose(group).best ?: return@mapNotNull null
        group.filter { it.mime == currentMime && it.hardware == best.hardware &&
            it.cadence == best.cadence && it.hdr == best.hdr }.maxByOrNull { maxOf(it.average, it.peak) } ?: best
    }.sortedByDescending { it.pixels }

/** A single media item owns this menu. No device-wide quality or speed preference. */
internal class PlaybackMenu {
    var visible by mutableStateOf(false)
        private set
    private var speedTab by mutableStateOf(false)
    private var cursor by mutableIntStateOf(0)
    private var rows by mutableStateOf(emptyList<VideoOption>())
    var fixed by mutableStateOf<VideoOption?>(null)
        private set
    var speed by mutableFloatStateOf(1f)
    private val last get() = if (speedTab) playbackSpeeds.lastIndex else rows.size
    private val checked get() = if (speedTab) playbackSpeeds.indexOf(speed) else rows.indexOf(fixed) + 1

    fun update(options: List<VideoOption>, limits: VideoLimits, strictAvc: Boolean, currentMime: String?) {
        val choices = qualityChoices(options.map { it.track }, limits, strictAvc, currentMime)
        rows = choices.map { track -> options.first { it.track == track } }
        if (fixed !in rows) fixed = null
        cursor = cursor.coerceIn(0, last)
    }

    fun handle(key: Int, repeat: Int, player: Player): String? {
        if (!visible) {
            if (key != KeyEvent.KEYCODE_DPAD_UP) return null
            if (repeat == 0) {
                visible = true
                speedTab = false
                cursor = checked
            }
            return ""
        }
        when (key) {
            KeyEvent.KEYCODE_BACK -> visible = false
            KeyEvent.KEYCODE_DPAD_LEFT, KeyEvent.KEYCODE_DPAD_RIGHT -> {
                speedTab = !speedTab
                cursor = checked.coerceAtLeast(0)
            }
            KeyEvent.KEYCODE_DPAD_DOWN -> cursor = if (cursor == last) 0 else cursor + 1
            KeyEvent.KEYCODE_DPAD_UP -> cursor = if (cursor == 0) last else cursor - 1
            KeyEvent.KEYCODE_DPAD_CENTER, KeyEvent.KEYCODE_ENTER -> {
                visible = false
                if (speedTab) {
                    speed = playbackSpeeds[cursor]
                    player.setPlaybackSpeed(speed)
                    return "播放速度 ${speedLabel(speed)}"
                }
                fixed = rows.getOrNull(cursor - 1)
                player.trackSelectionParameters = player.trackSelectionParameters.buildUpon()
                    .clearOverridesOfType(C.TRACK_TYPE_VIDEO)
                    .apply { fixed?.let { setOverrideForType(it.override()) } }
                    .build()
                return fixed?.let { manualQualityStatus(it.track.height, player.videoSize.height) + " · " + it.track.label } ?: "清晰度 自动"
            }
            else -> return null
        }
        return ""
    }

    @Composable
    fun Panel(modifier: Modifier) {
        if (!visible) return
        Column(
            modifier.width(328.dp).background(Color(0xF5111C30), RoundedCornerShape(18.dp)).padding(16.dp),
            verticalArrangement = Arrangement.spacedBy(5.dp),
        ) {
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                listOf("清晰度", "播放速度").forEachIndexed { i, label ->
                    val active = speedTab == (i == 1)
                    Box(Modifier.weight(1f).background(if (active) Color(0xffdceaff) else Color(0xff253650),
                        RoundedCornerShape(9.dp)).padding(vertical = 8.dp), contentAlignment = Alignment.Center) {
                        Text(label, color = if (active) Color(0xff133b76) else Color(0xffc6d5ed),
                            fontSize = 17.sp, fontWeight = FontWeight.Bold)
                    }
                }
            }
            val start = (cursor - 3).coerceIn(0, (last - 6).coerceAtLeast(0))
            for (index in start..minOf(start + 6, last)) {
                val track = if (speedTab) null else rows.getOrNull(index - 1)?.track
                val label = when {
                    speedTab -> speedLabel(playbackSpeeds[index]) + if (index == 0) "  正常" else ""
                    track == null -> "自动 · 根据带宽调整"
                    else -> "${track.height}p" + (if (track.cadence > 0) "  ${track.cadence} fps" else "") +
                        "  ${track.label}" + if (track.hdr) " HDR" else ""
                }
                Text(
                    (if (index == checked) "✓  " else "     ") + label,
                    modifier = Modifier.fillMaxWidth().background(
                        if (index == cursor) Color(0xff2063d9) else Color.Transparent, RoundedCornerShape(8.dp),
                    ).padding(horizontal = 10.dp, vertical = 7.dp),
                    color = Color.White, fontSize = 16.sp, maxLines = 1,
                )
            }
            Text("← → 切换   ↑ ↓ 选择   OK 确认   返回关闭", color = Color(0xffbdcde1), fontSize = 13.sp)
        }
    }
}
