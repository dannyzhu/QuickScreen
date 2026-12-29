@file:androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)

package com.quickscreen.tv.airplay

import android.content.Context
import android.graphics.Typeface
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
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.media3.common.C
import androidx.media3.common.Player
import androidx.media3.common.TrackSelectionOverride
import androidx.media3.common.Tracks
import androidx.media3.ui.CaptionStyleCompat
import androidx.media3.ui.SubtitleView
import java.util.Locale

private data class TextTrack(
    val language: SubtitleLanguage,
    val label: String,
    val override: TrackSelectionOverride,
)

private fun Tracks.subtitleTracks(): List<TextTrack> = buildList {
    for (group in groups) {
        if (group.type != C.TRACK_TYPE_TEXT) continue
        for (i in 0 until group.length) {
            if (!group.isTrackSupported(i)) continue
            val format = group.getTrackFormat(i)
            val locale = Locale.forLanguageTag(format.language.orEmpty().replace('_', '-'))
            val tag = locale.toLanguageTag()
            val label = format.label?.takeIf { it.isNotBlank() } ?: locale.getDisplayName(Locale.SIMPLIFIED_CHINESE)
            add(TextTrack(
                SubtitleLanguage(tag, (format.selectionFlags and C.SELECTION_FLAG_DEFAULT) != 0),
                label.ifBlank { "字幕轨道 ${size + 1}" },
                TrackSelectionOverride(group.mediaTrackGroup, i),
            ))
        }
    }
}

internal class SubtitleMenu(context: Context) {
    private val preferences = context.getSharedPreferences("video_subtitles", Context.MODE_PRIVATE)
    private val systemLanguage = context.resources.configuration.locales[0].toLanguageTag()
    private var settings by mutableStateOf(SubtitleSettings.restore(preferences.getString("selection", null)))
    private var tracks by mutableStateOf(emptyList<TextTrack>())
    // A group/track is meaningful only within this media item. Keep it for duplicate or untagged tracks.
    private var manual by mutableStateOf<TextTrack?>(null)
    private val selected: Int?
        get() = manual?.let { tracks.indexOf(it).takeIf { index -> index >= 0 } }
            ?: settings.selectedIndex(tracks.map { it.language }, systemLanguage)
    private val checked: Int
        get() = when {
            settings.language == "auto" -> 1
            else -> selected?.plus(2) ?: 0
        }

    private var cursor by mutableIntStateOf(-1)
    val visible get() = cursor >= 0
    private val sizeRow get() = tracks.size + 2
    private val backgroundRow get() = sizeRow + 1
    private val lastRow get() = backgroundRow + 1
    private val sizes = listOf("小", "标准", "大")
    private val backgrounds = listOf("透明", "半透明", "不透明")

    fun update(tracks: Tracks) {
        this.tracks = tracks.subtitleTracks()
        if (visible) cursor = cursor.coerceAtMost(lastRow)
    }

    @Composable
    fun Bind(player: Player, compatibilityMode: Boolean) {
        val target = if (compatibilityMode) null else selected?.let { tracks[it].override }
        LaunchedEffect(player, target, compatibilityMode) {
            val params = player.trackSelectionParameters.buildUpon()
                .clearOverridesOfType(C.TRACK_TYPE_TEXT)
                .setTrackTypeDisabled(C.TRACK_TYPE_TEXT, target == null)
                .apply { if (target != null) setOverrideForType(target) }
                .build()
            if (player.trackSelectionParameters != params) player.trackSelectionParameters = params
        }
    }

    fun style(view: SubtitleView) {
        view.setApplyEmbeddedStyles(false)
        view.setBottomPaddingFraction(0f)
        view.setPadding(view.paddingLeft, view.paddingTop, view.paddingRight,
            settings.bottomPixels(view.resources.displayMetrics.density))
        view.setFractionalTextSize(when (settings.size) { 0 -> .040f; 2 -> .071f; else -> .053f }, true)
        val background = when (settings.background) { 0 -> 0; 2 -> 0xff000000.toInt(); else -> 0x99000000.toInt() }
        view.setStyle(CaptionStyleCompat(
            android.graphics.Color.WHITE, background, android.graphics.Color.TRANSPARENT,
            CaptionStyleCompat.EDGE_TYPE_OUTLINE, android.graphics.Color.BLACK, Typeface.DEFAULT,
        ))
    }

    private fun save(next: SubtitleSettings) {
        settings = next
        preferences.edit().putString("selection", next.encode()).apply()
    }

    fun handle(key: Int, repeat: Int): Boolean {
        if (!visible) {
            if (key != KeyEvent.KEYCODE_DPAD_DOWN && key != KeyEvent.KEYCODE_CAPTIONS) return false
            if (repeat == 0) cursor = checked
            return true
        }
        when (key) {
            KeyEvent.KEYCODE_BACK, KeyEvent.KEYCODE_CAPTIONS -> cursor = -1
            KeyEvent.KEYCODE_DPAD_DOWN -> cursor = if (cursor == lastRow) 0 else cursor + 1
            KeyEvent.KEYCODE_DPAD_UP -> cursor = if (cursor == 0) lastRow else cursor - 1
            KeyEvent.KEYCODE_DPAD_LEFT, KeyEvent.KEYCODE_DPAD_RIGHT,
            KeyEvent.KEYCODE_DPAD_CENTER, KeyEvent.KEYCODE_ENTER -> {
                val step = if (key == KeyEvent.KEYCODE_DPAD_LEFT) 2 else 1
                when (cursor) {
                    sizeRow -> save(settings.copy(size = (settings.size + step) % 3))
                    lastRow -> save(settings.stepBottom(when (key) {
                        KeyEvent.KEYCODE_DPAD_LEFT -> -1
                        KeyEvent.KEYCODE_DPAD_RIGHT -> 1
                        else -> 0
                    }))
                    backgroundRow -> save(settings.copy(background = (settings.background + step) % 3))
                    else -> if (key == KeyEvent.KEYCODE_DPAD_CENTER || key == KeyEvent.KEYCODE_ENTER) {
                        manual = tracks.getOrNull(cursor - 2)
                        val tag = manual?.language?.tag?.takeUnless { it == "und" }
                        save(settings.copy(language = if (cursor == 1) "auto" else tag ?: "off"))
                        cursor = -1
                    }
                }
            }
            else -> return false
        }
        return true
    }

    @Composable
    fun Panel(modifier: Modifier, compatibilityMode: Boolean) {
        if (!visible) return
        Column(
            modifier.width(312.dp).background(Color(0xF5111C30), RoundedCornerShape(18.dp)).padding(16.dp),
            verticalArrangement = Arrangement.spacedBy(4.dp),
        ) {
            Text("字幕设置", color = Color.White, fontSize = 21.sp, fontWeight = FontWeight.Bold)
            val status = when {
                compatibilityMode -> "兼容播放模式已停用字幕"
                tracks.isEmpty() -> "当前片源没有可选字幕"
                selected == null && settings.language !in listOf("off", "auto") -> "片源缺少已保存的语言，字幕已关闭"
                else -> "↑↓ 选择   OK 确认   返回关闭菜单"
            }
            Text(status, color = Color(0xffbdcde1), fontSize = 13.sp)
            val start = (cursor - 3).coerceIn(0, (lastRow - 6).coerceAtLeast(0))
            for (row in start..minOf(start + 6, lastRow)) {
                val label = when (row) {
                    0 -> "关闭字幕"
                    1 -> "自动选择" + (if (checked == 1) selected?.let { " · " + tracks[it].label }.orEmpty() else "")
                    sizeRow -> "字幕大小    ‹  ${sizes[settings.size]}  ›"
                    lastRow -> "底部间距    ‹  ${settings.bottomDp} dp  ›"
                    backgroundRow -> "字幕背景    ‹  ${backgrounds[settings.background]}  ›"
                    else -> tracks[row - 2].label
                }
                Text(
                    text = (if (row == checked && !compatibilityMode) "✓  " else "     ") + label,
                    modifier = Modifier.fillMaxWidth()
                        .background(if (row == cursor) Color(0xff2063d9) else Color.Transparent, RoundedCornerShape(8.dp))
                        .padding(horizontal = 10.dp, vertical = 7.dp),
                    maxLines = 1, overflow = TextOverflow.Ellipsis, fontSize = 16.sp, color = Color.White,
                )
            }
            Text((if (cursor == lastRow) "← → 调整 1 dp · OK 恢复 3 dp" else "← → 调整样式") + if (lastRow > 6) "    ${cursor + 1} / ${lastRow + 1}" else "",
                color = Color(0xffbdcde1), fontSize = 13.sp)
        }
    }
}
