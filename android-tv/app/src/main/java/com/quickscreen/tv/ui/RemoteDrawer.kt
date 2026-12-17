package com.quickscreen.tv.ui

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.slideInHorizontally
import androidx.compose.animation.slideOutHorizontally
import androidx.compose.foundation.background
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
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.quickscreen.tv.security.PendingPairingRequest
import kotlinx.coroutines.delay

/**
 * Hidden TV remote operations drawer summoned via OK (standby/audio) or Menu key (anytime, including video casting).
 * Requests D-pad focus on the first safe action upon opening.
 */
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
    onToggleWallpaperMotion: (Boolean) -> Unit = {},
    onCheckUpdate: () -> Unit,
    overlayPermissionMissing: Boolean = false,
    onOpenOverlayPermissionGuide: () -> Unit = {},
    modifier: Modifier = Modifier,
) {
    var confirmPasswordReset by remember { mutableStateOf(false) }
    val firstSafeFocusRequester = remember { FocusRequester() }

    LaunchedEffect(uiState.remoteDrawerOpen) {
        if (uiState.remoteDrawerOpen) {
            runCatching { firstSafeFocusRequester.requestFocus() }
        }
    }

    AnimatedVisibility(
        visible = uiState.remoteDrawerOpen,
        enter = slideInHorizontally(initialOffsetX = { it }),
        exit = slideOutHorizontally(targetOffsetX = { it }),
        modifier = modifier,
    ) {
        Column(
            modifier = Modifier
                .width(410.dp)
                .fillMaxHeight()
                .background(Color(0xF20B1220))
                .padding(24.dp)
                .verticalScroll(rememberScrollState()),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Text(
                text = "QuickScreen 运维面板",
                color = Color.White,
                fontSize = 22.sp,
                fontWeight = FontWeight.Bold,
            )

            val airplayStatus = when {
                uiState.airplayAvailability.listening && uiState.airplayAvailability.mdnsPublished ->
                    "已就绪 (:${uiState.airplayAvailability.listeningPort})"
                uiState.airplayAvailability.listening ->
                    "监听中 (:${uiState.airplayAvailability.listeningPort})"
                else -> "未启动"
            }
            val directStatus = if (uiState.directListening) "已就绪 (:${uiState.directPort})" else "未启动"
            val codeOrAddr = uiState.quickCode ?: if (uiState.lanIp.isNotBlank()) "${uiState.lanIp}:${uiState.directPort}" else "---"

            Text(
                text = "局域网 IP：${uiState.lanIp.ifBlank { "未连接" }}\n" +
                    "快连码 / 地址：$codeOrAddr\n" +
                    "Web 管理：:${uiState.webPort}  ·  Direct：$directStatus\n" +
                    "AirPlay 引擎：$airplayStatus",
                color = Color(0xFF94A3B8),
                fontSize = 13.sp,
            )

            // R5: Display TV's Direct TLS certificate SHA-256 fingerprint in 4-char blocks for Mac comparison
            uiState.formattedDirectCertFingerprint?.let { fp ->
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(12.dp))
                        .background(Color(0x1EFFFFFF))
                        .padding(12.dp),
                    verticalArrangement = Arrangement.spacedBy(4.dp),
                ) {
                    Text(
                        text = "Direct TLS 证书指纹 (SHA-256)",
                        color = Color(0xFF93C5FD),
                        fontSize = 12.sp,
                        fontWeight = FontWeight.SemiBold,
                    )
                    Text(
                        text = fp,
                        color = Color(0xFFE2E8F0),
                        fontSize = 11.sp,
                        fontFamily = FontFamily.Monospace,
                        lineHeight = 16.sp,
                    )
                }
            }

            // First safe action — always receives initial D-pad focus on open
            Button(
                onClick = onToggleTempQr,
                modifier = Modifier
                    .fillMaxWidth()
                    .focusRequester(firstSafeFocusRequester),
            ) {
                Text(if (uiState.temporaryShowQr) "隐藏临时二维码" else "临时显示左下角配置二维码 (60s)")
            }

            if (uiState.session.isBusy) {
                Button(onClick = onForceDisconnect, modifier = Modifier.fillMaxWidth()) {
                    Text("强制断开当前投屏 (${uiState.session.activeCaster ?: "设备"})")
                }
            }

            // E4: Managed Pairing authorized sessions list + instant revoke-all button
            if (uiState.config.security.managedPairingRequired || uiState.approvedPairingSessions.isNotEmpty()) {
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(12.dp))
                        .background(Color(0x1E3B82F6))
                        .padding(12.dp),
                    verticalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    Text(
                        text = "受管模式已授权浏览器 (${uiState.approvedPairingSessions.size})",
                        color = Color(0xFF93C5FD),
                        fontSize = 13.sp,
                        fontWeight = FontWeight.Bold,
                    )
                    if (uiState.approvedPairingSessions.isEmpty()) {
                        Text(
                            text = "当前无已授权的网页管理会话（手机发起请求后将在此屏幕确认）",
                            color = Color(0xFFCBD5E1),
                            fontSize = 12.sp,
                        )
                    } else {
                        val now = System.currentTimeMillis()
                        uiState.approvedPairingSessions.forEach { sess ->
                            val remainMin = ((sess.expiresAtMs - now).coerceAtLeast(0L) / 60_000L) + 1L
                            Text(
                                text = "• ${sess.clientLabel} (${sess.remoteAddress}) · 剩余约 ${remainMin} 分钟",
                                color = Color.White,
                                fontSize = 12.sp,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                        OutlinedButton(
                            onClick = onRevokeAllPairingSessions,
                            modifier = Modifier.fillMaxWidth(),
                        ) {
                            Text("立即撤销全部授权", color = Color(0xFFFCA5A5))
                        }
                    }
                }
            }

            OutlinedButton(
                onClick = { confirmPasswordReset = true },
                modifier = Modifier.fillMaxWidth(),
            ) {
                Text("一键重置网页管理员密码", color = Color(0xFFFCA5A5))
            }

            DrawerSwitchRow(
                label = "开机自动启动",
                subtitle = if (overlayPermissionMissing) {
                    "未授予悬浮窗权限，Android 10+ 开机可能无法自动拉起前台画面"
                } else {
                    null
                },
                checked = uiState.config.system.autoStartOnBoot,
                onCheckedChange = onToggleAutoStart,
            )
            if (overlayPermissionMissing) {
                OutlinedButton(
                    onClick = onOpenOverlayPermissionGuide,
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Text("前往开启悬浮窗权限", color = Color(0xFFFCD34D))
                }
            }
            DrawerSwitchRow(
                label = "保持常亮防休眠",
                checked = uiState.config.system.keepScreenOn,
                onCheckedChange = onToggleKeepScreenOn,
            )
            DrawerSwitchRow(
                label = "OLED 像素微移防烧屏",
                checked = uiState.config.system.oledPixelShift,
                onCheckedChange = onToggleOledShift,
            )
            DrawerSwitchRow(
                label = "背景图片灵动动效",
                checked = uiState.config.wallpapers.dynamicMotion,
                onCheckedChange = onToggleWallpaperMotion,
            )

            OutlinedButton(onClick = onCheckUpdate, modifier = Modifier.fillMaxWidth()) {
                Text("手动检查 GitHub 版本更新", color = Color.White)
            }

            Spacer(modifier = Modifier.height(8.dp))
            TextButton(onClick = onDismiss, modifier = Modifier.fillMaxWidth()) {
                Text("关闭面板 (返回键)", color = Color(0xFF93C5FD))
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

/**
 * E4: Prominent D-Pad-focusable TV on-screen Managed Pairing confirmation dialog.
 * Displays the requesting browser label, remote IP, and 6-digit verification code so a local
 * operator physically in front of the TV can approve (30 min) or reject the management request.
 */
@Composable
fun ManagedPairingApprovalOverlay(
    request: PendingPairingRequest?,
    onApprove: (PendingPairingRequest) -> Unit,
    onReject: (PendingPairingRequest) -> Unit,
    modifier: Modifier = Modifier,
) {
    if (request == null) return

    var remainingSec by remember(request.requestId) {
        mutableStateOf(((request.expiresAtMs - System.currentTimeMillis()) / 1_000L).coerceAtLeast(0L).toInt())
    }
    val approveFocusRequester = remember(request.requestId) { FocusRequester() }

    LaunchedEffect(request.requestId) {
        runCatching { approveFocusRequester.requestFocus() }
        while (remainingSec > 0) {
            delay(1_000L)
            remainingSec = ((request.expiresAtMs - System.currentTimeMillis()) / 1_000L).coerceAtLeast(0L).toInt()
        }
    }

    val formattedCode = request.verificationCode.chunked(3).joinToString(" ")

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
                text = "以下浏览器正在请求大屏配置管理权限",
                color = Color.White,
                fontSize = 22.sp,
                fontWeight = FontWeight.Bold,
                textAlign = TextAlign.Center,
            )

            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .clip(RoundedCornerShape(16.dp))
                    .background(Color(0x22FFFFFF))
                    .padding(horizontal = 20.dp, vertical = 14.dp),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                Text(
                    text = "请求设备：${request.clientLabel}",
                    color = Color.White,
                    fontSize = 16.sp,
                    fontWeight = FontWeight.SemiBold,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                Text(
                    text = "来源地址：${request.remoteAddress}",
                    color = Color(0xFFCBD5E1),
                    fontSize = 14.sp,
                )
            }

            Column(
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(4.dp),
            ) {
                Text(
                    text = "请核对手机端显示的 6 位验证码",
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
                    onClick = { onApprove(request) },
                    modifier = Modifier
                        .weight(1f)
                        .focusRequester(approveFocusRequester),
                ) {
                    Text("批准管理授权 (30分钟)")
                }
                OutlinedButton(
                    onClick = { onReject(request) },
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
                text = "开机自动启动 · 权限引导",
                color = Color(0xFFFCD34D),
                fontSize = 15.sp,
                fontWeight = FontWeight.Bold,
            )
            Text(
                text = "需开启「悬浮窗权限」以支持开机自启",
                color = Color.White,
                fontSize = 22.sp,
                fontWeight = FontWeight.Bold,
                textAlign = TextAlign.Center,
            )
            Text(
                text = "Android 10 及以上电视系统限制应用在开机后台直接启动前台画面。授予「显示在其他应用上层 / 悬浮窗权限」后，电视通电开机时 QuickScreen 可自动展示待机画面并监听投屏。",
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

@Composable
private fun DrawerSwitchRow(
    label: String,
    checked: Boolean,
    onCheckedChange: (Boolean) -> Unit,
    subtitle: String? = null,
) {
    Row(
        modifier = Modifier.fillMaxWidth(),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.SpaceBetween,
    ) {
        Column(
            modifier = Modifier
                .weight(1f)
                .padding(end = 12.dp),
            verticalArrangement = Arrangement.spacedBy(2.dp),
        ) {
            Text(text = label, color = Color.White, fontSize = 15.sp)
            if (!subtitle.isNullOrBlank()) {
                Text(
                    text = subtitle,
                    color = Color(0xFFFCD34D),
                    fontSize = 12.sp,
                    lineHeight = 16.sp,
                )
            }
        }
        Switch(checked = checked, onCheckedChange = onCheckedChange)
    }
}
