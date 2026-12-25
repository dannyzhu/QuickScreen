package com.quickscreen.tv.ui

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.slideInHorizontally
import androidx.compose.animation.slideOutHorizontally
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.BringIntoViewSpec
import androidx.compose.foundation.gestures.LocalBringIntoViewSpec
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.focus.focusProperties
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.semantics.Role
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.ExperimentalComposeUiApi
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.runtime.rememberCoroutineScope
import kotlinx.coroutines.launch
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.delay

/**
 * Hidden TV remote operations drawer summoned via OK (standby/audio) or Menu key (anytime, including video casting).
 * Requests D-pad focus on the first safe action upon opening.
 */
@OptIn(ExperimentalFoundationApi::class, ExperimentalComposeUiApi::class)
@Composable
fun RemoteAdminDrawer(
    uiState: QuickScreenUiState,
    onDismiss: () -> Unit,
    onToggleTempQr: () -> Unit,
    onForceDisconnect: () -> Unit,
    onResetAdminPassword: () -> Unit,
    onRevokeAllPairingSessions: () -> Unit,
    onToggleAutoStart: (Boolean) -> Unit,
    onToggleKeepScreenOn: (Boolean) -> Unit,
    onToggleOledShift: (Boolean) -> Unit,
    onToggleDiagnosticsHud: (Boolean) -> Unit = {},
    onToggleDiagnosticsEnabled: (Boolean) -> Unit = {},
    onToggleWallpaperHdr: (Boolean) -> Unit = {},
    onToggleWallpaperUhd: (Boolean) -> Unit = {},
    onToggleWallpaperMotion: (Boolean) -> Unit = {},
    updates: com.quickscreen.tv.update.TvUpdates,
    onCheckUpdate: () -> Unit,
    onInstallUpdate: () -> Unit,
    overlayPermissionMissing: Boolean = false,
    onOpenOverlayPermissionGuide: () -> Unit = {},
    modifier: Modifier = Modifier,
) {
    var showLicenses by remember { mutableStateOf(false) }
    if (showLicenses) LicenseDialog { showLicenses = false }
    var confirmPasswordReset by remember { mutableStateOf(false) }
    AnimatedVisibility(
        visible = uiState.remoteDrawerOpen,
        enter = slideInHorizontally(initialOffsetX = { it }),
        exit = slideOutHorizontally(targetOffsetX = { it }),
        modifier = modifier,
    ) {
        val first = remember { FocusRequester() }
        val scroll = rememberScrollState()
        var atFirst by remember { mutableStateOf(false) }
        LaunchedEffect(uiState.remoteDrawerOpen) {
            if (uiState.remoteDrawerOpen) {
                first.requestFocus()
                scroll.scrollTo(0)
            }
        }
        LaunchedEffect(atFirst) {
            if (atFirst) scroll.scrollTo(0)
        }

        Column(
            modifier = Modifier
                .width(344.dp)
                .fillMaxHeight()
                .background(Color(0xFA0D1626))
                .padding(start = 18.dp, end = 24.dp, top = 18.dp, bottom = 16.dp),
        ) {
            Text(
                text = "QuickScreen 运维面板",
                color = Color.White,
                fontSize = 18.sp,
                lineHeight = 23.sp,
                fontWeight = FontWeight.Bold,
            )
            Spacer(Modifier.height(8.dp))
            // TV's default pivot moves even fully visible controls, hiding the non-focusable
            // network information above the first row. Only scroll at the viewport edges.
            CompositionLocalProvider(LocalBringIntoViewSpec provides DrawerScrollSpec) {
                Column(
                    modifier = Modifier.weight(1f).verticalScroll(scroll),
                    verticalArrangement = Arrangement.spacedBy(5.dp),
                ) {
                    DrawerConnectionInfo(uiState)
                    DrawerRow(
                        label = if (uiState.temporaryShowQr) "隐藏临时二维码" else "显示配置二维码（60 秒）",
                        onClick = onToggleTempQr,
                        modifier = Modifier.focusRequester(first)
                            .focusProperties { up = FocusRequester.Cancel }
                            .onFocusChanged { atFirst = it.isFocused },
                    )
                    if (uiState.isBusy) {
                        DrawerRow("强制断开当前投屏", onForceDisconnect)
                    }

                    // E4: Managed Pairing authorized sessions list + instant revoke-all button
                    if (uiState.config.security.managedPairingRequired || uiState.pairingExpirationsMs.isNotEmpty()) {
                        Column(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clip(RoundedCornerShape(12.dp))
                                .background(Color(0x1E3B82F6))
                                .padding(8.dp),
                            verticalArrangement = Arrangement.spacedBy(4.dp),
                        ) {
                            Text(
                                text = "受管模式已授权浏览器 (${uiState.pairingExpirationsMs.size})",
                                color = Color(0xFF93C5FD),
                                fontSize = 13.sp,
                                fontWeight = FontWeight.Bold,
                            )
                            if (uiState.pairingExpirationsMs.isEmpty()) {
                                Text(
                                    text = "当前无已授权的网页管理会话（手机发起请求后将在此屏幕确认）",
                                    color = Color(0xFFCBD5E1),
                                    fontSize = 12.sp,
                                )
                            } else {
                                val now = System.currentTimeMillis()
                                uiState.pairingExpirationsMs.forEach { expiresAtMs ->
                                    val remainMin = ((expiresAtMs - now).coerceAtLeast(0L) / 60_000L) + 1L
                                    Text(
                                        text = "• 授权剩余约 ${remainMin} 分钟",
                                        color = Color.White,
                                        fontSize = 12.sp,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                    )
                                }
                                DrawerRow("立即撤销全部授权", onRevokeAllPairingSessions, tint = Color(0xFFFFB4AF))
                            }
                        }
                    }
                    DrawerRow("重置网页管理员密码", { confirmPasswordReset = true }, tint = Color(0xFFFFB4AF))
                    DrawerToggle("开机自动启动", uiState.config.system.autoStartOnBoot, onToggleAutoStart)
                    if (overlayPermissionMissing) {
                        DrawerRow(
                            "开启悬浮窗权限",
                            onOpenOverlayPermissionGuide,
                            tint = Color(0xFFFCD34D),
                            note = "用于后台收到投屏时自动打开 QuickScreen",
                        )
                    }
                    DrawerToggle("欢迎页保持常亮", uiState.config.system.keepScreenOn, onToggleKeepScreenOn)
                    DrawerToggle("OLED 像素微移防烧屏", uiState.config.system.oledPixelShift, onToggleOledShift)
                    DrawerToggle("允许投屏前完整检测", uiState.config.security.diagnosticsEnabled, onToggleDiagnosticsEnabled)
                    DrawerToggle("性能与参数调试浮层", uiState.config.system.showDiagnosticsHud, onToggleDiagnosticsHud)
                    DrawerToggle("背景图片灵动动效", uiState.config.wallpapers.dynamicMotion, onToggleWallpaperMotion)
                    DrawerToggle("HDR 壁纸（自动适配）", uiState.config.wallpapers.hdrEnabled, onToggleWallpaperHdr)
                    DrawerToggle("待机 4K 解码与渲染", uiState.config.wallpapers.uhdDecode, onToggleWallpaperUhd)
                    DrawerToggle("每天自动检查更新", updates.automatic) {
                        updates.configure(it, updates.download)
                    }
                    if (updates.automatic) {
                        DrawerToggle("空闲时自动下载更新", updates.download) { updates.configure(true, it) }
                    }
                    DrawerRow("关于 QuickScreen · 开源许可", { showLicenses = true })
                    DrawerRow("检查更新", onCheckUpdate, note = updates.note)
                    updates.action?.let { DrawerRow(it, onInstallUpdate, note = "安装需在电视上确认") }
                    DrawerRow(
                        "关闭面板", onDismiss, tint = Color(0xFFA6CEFF),
                        modifier = Modifier.focusProperties { down = FocusRequester.Cancel },
                    )
                }
            }
            Row(
                modifier = Modifier.fillMaxWidth().padding(top = 8.dp),
                horizontalArrangement = Arrangement.SpaceBetween,
            ) {
                Text("↑↓ 选择    OK 确认    返回 关闭", color = Color(0xFFB8C8DD), fontSize = 12.sp)
                if (scroll.canScrollForward) {
                    Text("更多 ↓", color = Color(0xFF94C6FF), fontSize = 12.sp)
                }
            }
        }
    }

    if (confirmPasswordReset) {
        AlertDialog(
            onDismissRequest = { confirmPasswordReset = false },
            title = { Text("确认重置管理员密码？") },
            text = { Text("重置后将立即注销所有已登录的手机管理会话，并恢复免密管理模式。") },
            confirmButton = {
                TextButton(
                    onClick = {
                        confirmPasswordReset = false
                        onResetAdminPassword()
                    },
                ) {
                    Text("确认重置")
                }
            },
            dismissButton = {
                TextButton(onClick = { confirmPasswordReset = false }) {
                    Text("取消")
                }
            },
        )
    }
}

/** Only the short-lived code is needed to match a browser request on a public TV. */
@Composable
fun ManagedPairingApprovalOverlay(
    verificationCode: String,
    expiresAtMs: Long,
    onApprove: () -> Unit,
    onReject: () -> Unit,
    modifier: Modifier = Modifier,
) {
    var remainingSec by remember(verificationCode) {
        mutableStateOf(((expiresAtMs - System.currentTimeMillis()) / 1_000L).coerceAtLeast(0L).toInt())
    }
    val approveFocusRequester = remember(verificationCode) { FocusRequester() }

    LaunchedEffect(verificationCode) {
        runCatching { approveFocusRequester.requestFocus() }
        while (remainingSec > 0) {
            delay(1_000L)
            remainingSec = ((expiresAtMs - System.currentTimeMillis()) / 1_000L).coerceAtLeast(0L).toInt()
        }
    }

    val formattedCode = verificationCode.chunked(3).joinToString(" ")

    Box(
        modifier = modifier
            .fillMaxSize()
            .background(Color(0xBB020617)),
        contentAlignment = Alignment.Center,
    ) {
        Column(
            modifier = Modifier
                .width(560.dp)
                .clip(RoundedCornerShape(24.dp))
                .background(Color(0xFF0F172A))
                .padding(32.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(16.dp),
        ) {
            Text(
                text = "受管模式 · 本机管理配对确认",
                color = Color(0xFF93C5FD),
                fontSize = 15.sp,
                fontWeight = FontWeight.Bold,
            )
            Text(
                text = "有浏览器请求管理大屏配置",
                color = Color.White,
                fontSize = 22.sp,
                fontWeight = FontWeight.Bold,
                textAlign = TextAlign.Center,
            )

            Column(
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(4.dp),
            ) {
                Text(
                    text = "仅在手机上的 6 位验证码一致时批准",
                    color = Color(0xFF94A3B8),
                    fontSize = 14.sp,
                )
                Text(
                    text = formattedCode,
                    color = Color(0xFFFCD34D),
                    fontSize = 44.sp,
                    fontWeight = FontWeight.Bold,
                    fontFamily = FontFamily.Monospace,
                    letterSpacing = 6.sp,
                )
                Text(
                    text = "请求剩余有效时间：${remainingSec}s",
                    color = Color(0xFF94A3B8),
                    fontSize = 13.sp,
                )
            }

            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(16.dp),
            ) {
                Button(
                    onClick = onApprove,
                    modifier = Modifier
                        .weight(1f)
                        .focusRequester(approveFocusRequester),
                ) {
                    Text("批准管理授权 (30分钟)")
                }
                OutlinedButton(
                    onClick = onReject,
                    modifier = Modifier.weight(0.6f),
                ) {
                    Text("拒绝", color = Color(0xFFFCA5A5))
                }
            }
        }
    }
}

@Composable
fun AutoStartOverlayPermissionOverlay(
    visible: Boolean,
    onOpenSettings: () -> Unit,
    onLater: () -> Unit,
    modifier: Modifier = Modifier,
) {
    if (!visible) return

    val openSettingsFocusRequester = remember { FocusRequester() }
    LaunchedEffect(visible) {
        runCatching { openSettingsFocusRequester.requestFocus() }
    }

    Box(
        modifier = modifier
            .fillMaxSize()
            .background(Color(0xBB020617)),
        contentAlignment = Alignment.Center,
    ) {
        Column(
            modifier = Modifier
                .width(560.dp)
                .clip(RoundedCornerShape(24.dp))
                .background(Color(0xFF0F172A))
                .padding(32.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(16.dp),
        ) {
            Text(
                text = "后台投屏与开机启动",
                color = Color(0xFFFCD34D),
                fontSize = 15.sp,
                fontWeight = FontWeight.Bold,
            )
            Text(
                text = "允许 QuickScreen 自动显示投屏画面",
                color = Color.White,
                fontSize = 22.sp,
                fontWeight = FontWeight.Bold,
                textAlign = TextAlign.Center,
            )
            Text(
                text = "在系统设置中允许 QuickScreen「显示在其他应用上层」。这样在桌面或使用其他应用时，收到投屏就能自动打开接收画面。若电视仍限制后台启动，请先手动打开 QuickScreen。",
                color = Color(0xFFCBD5E1),
                fontSize = 14.sp,
                lineHeight = 22.sp,
                textAlign = TextAlign.Center,
            )
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(16.dp),
            ) {
                Button(
                    onClick = onOpenSettings,
                    modifier = Modifier
                        .weight(1f)
                        .focusRequester(openSettingsFocusRequester),
                ) {
                    Text("前往开启悬浮窗权限")
                }
                OutlinedButton(
                    onClick = onLater,
                    modifier = Modifier.weight(0.6f),
                ) {
                    Text("稍后再说", color = Color(0xFFCBD5E1))
                }
            }
        }
    }
}

@OptIn(ExperimentalFoundationApi::class)
private object DrawerScrollSpec : BringIntoViewSpec

@Composable
private fun DrawerConnectionInfo(uiState: QuickScreenUiState) {
    val airplay = uiState.airplayAvailability
    val airplayStatus = when {
        airplay.listening && airplay.mdnsPublished -> "已就绪 (${airplay.listeningPort})"
        airplay.listening -> "监听中 (${airplay.listeningPort})"
        else -> "未启动"
    }
    val direct = if (uiState.directListening) "已就绪 (${uiState.directPort})" else "未启动"
    val code = uiState.quickCode ?: uiState.lanIp.takeIf { it.isNotBlank() }?.let { "$it:${uiState.directPort}" } ?: "---"
    Text(
        text = "局域网 IP  ${uiState.lanIp.ifBlank { "未连接" }}     Web  ${uiState.webPort}\n" +
            "快连码 / 地址  $code\nDirect  $direct     AirPlay  $airplayStatus",
        color = Color(0xFFBCCBE0),
        fontSize = 12.sp,
        lineHeight = 17.sp,
    )
    uiState.formattedDirectCertFingerprint?.let { fingerprint ->
        Column(
            modifier = Modifier.fillMaxWidth().background(Color(0xFF16253A), RoundedCornerShape(8.dp))
                .padding(horizontal = 10.dp, vertical = 6.dp),
        ) {
            Text(
                "Direct TLS 证书指纹 (SHA-256)", color = Color(0xFF96C9FF),
                fontSize = 11.sp, fontWeight = FontWeight.SemiBold,
            )
            Text(
                fingerprint, color = Color(0xFFDDE8F8), fontFamily = FontFamily.Monospace,
                fontSize = 11.sp, lineHeight = 14.sp,
            )
        }
    }
}

@Composable
private fun DrawerToggle(label: String, checked: Boolean, onChange: (Boolean) -> Unit) {
    DrawerRow(label = label, checked = checked, onClick = { onChange(!checked) })
}

@Composable
private fun DrawerRow(
    label: String,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    tint: Color = Color(0xFFEEF4FF),
    note: String? = null,
    checked: Boolean? = null,
) {
    var focused by remember { mutableStateOf(false) }
    val shape = RoundedCornerShape(8.dp)
    // One focus target per row. A switch's value stays visible independently of D-pad focus.
    val action = if (checked == null) Modifier.clickable(role = Role.Button, onClick = onClick)
        else Modifier.toggleable(checked, role = Role.Switch) { onClick() }
    Row(
        modifier = modifier.fillMaxWidth()
            .onFocusChanged { focused = it.isFocused }
            .clip(shape)
            .background(if (focused) Color(0xFF155CCB) else Color(0xFF1D2B40))
            .then(if (focused) Modifier.border(2.dp, Color.White, shape) else Modifier)
            .then(action)
            .heightIn(min = 36.dp)
            .padding(horizontal = 11.dp, vertical = 5.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Column(Modifier.weight(1f)) {
            Text(
                label, color = if (focused) Color.White else tint, fontSize = 14.sp,
                lineHeight = 19.sp, fontWeight = if (focused) FontWeight.Bold else FontWeight.Medium,
            )
            if (note != null) {
                Text(note, color = if (focused) Color.White else Color(0xFFD3DDEB), fontSize = 11.sp, lineHeight = 15.sp)
            }
        }
        if (checked != null) {
            Box(
                modifier = Modifier.size(34.dp, 19.dp)
                    .background(if (checked) Color(0xFF5CE2BD) else Color(0xFF67768B), CircleShape)
                    .padding(3.dp),
                contentAlignment = if (checked) Alignment.CenterEnd else Alignment.CenterStart,
            ) {
                Box(Modifier.size(13.dp).background(if (checked) Color(0xFF103B38) else Color.White, CircleShape))
            }
        }
    }
}

@Composable
private fun LicenseDialog(close: () -> Unit) {
    val context = androidx.compose.ui.platform.LocalContext.current
    var sections by remember { mutableStateOf(listOf("正在读取许可…")) }
    var index by remember { mutableStateOf(0) }
    LaunchedEffect(context) {
        sections = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
            try {
                val notices = context.assets.open("OpenSource.txt").bufferedReader().use { it.readText() }
                val ndk = context.assets.open("licenses/NDK-libcxx.txt").bufferedReader().use { it.readText() }
                notices.split("\n========== ").map { it.trim() } +
                    "Android NDK 27.2.12479018 · libc++ / libc++abi\n$ndk"
            } catch (_: java.io.IOException) {
                listOf("无法读取许可文件，请查看对应版本的源码。")
            }
        }
    }
    val focus = remember { FocusRequester() }
    val scroll = rememberScrollState()
    val scope = rememberCoroutineScope()
    LaunchedEffect(index) { scroll.scrollTo(0) }
    AlertDialog(
        modifier = Modifier.onPreviewKeyEvent { event ->
            val native = event.nativeKeyEvent
            val direction = when (native.keyCode) {
                android.view.KeyEvent.KEYCODE_DPAD_UP -> -1
                android.view.KeyEvent.KEYCODE_DPAD_DOWN -> 1
                else -> return@onPreviewKeyEvent false
            }
            if (native.action == android.view.KeyEvent.ACTION_DOWN) {
                scope.launch {
                    scroll.scrollTo((scroll.value + direction * scroll.viewportSize * 4 / 5)
                        .coerceIn(0, scroll.maxValue))
                }
            }
            true
        },
        onDismissRequest = close,
        title = { Text("QuickScreen · 开源许可   ${index + 1} / ${sections.size}") },
        text = {
            Column {
                Text("源码 github.com/dannyzhu/QuickScreen/releases", fontSize = 14.sp)
                Text("↑↓ 翻页    ← → 选择操作", fontSize = 12.sp)
                Text(sections[index], fontSize = 14.sp, lineHeight = 19.sp,
                    modifier = Modifier.heightIn(max = 240.dp).verticalScroll(scroll))
            }
        },
        confirmButton = {
            TextButton(onClick = close) { Text("关闭") }
        },
        dismissButton = {
            Row {
                TextButton(enabled = index > 0, onClick = { index-- }) { Text("上一项") }
                TextButton(modifier = Modifier.focusRequester(focus),
                    onClick = { index = (index + 1) % sections.size }) { Text("下一项") }
            }
        },
    )
    LaunchedEffect(Unit) { focus.requestFocus() }
}
