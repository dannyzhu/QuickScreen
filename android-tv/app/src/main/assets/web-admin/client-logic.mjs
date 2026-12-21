export const STYLE_LIMITS = {
  logoHeightDp: { min: 24, max: 160, defaultValue: 56 },
  titleFontSizeSp: { min: 18, max: 64, defaultValue: 32 },
  roomFontSizeSp: { min: 16, max: 48, defaultValue: 22 },
  timeFontSizeSp: { min: 32, max: 96, defaultValue: 54 },
  dateFontSizeSp: { min: 12, max: 32, defaultValue: 16 },
  panelWidthPct: { min: 24, max: 58, defaultValue: 38 },
  panelMarginTopDp: { min: 0, max: 96, defaultValue: 32 },
  panelMarginBottomDp: { min: 0, max: 96, defaultValue: 32 },
  panelMarginLeftDp: { min: 0, max: 96, defaultValue: 24 },
  panelMarginRightDp: { min: 0, max: 96, defaultValue: 32 },
  panelBgOpacityPct: { min: 0, max: 100, defaultValue: 78 },
  qrSizeDp: { min: 24, max: 180, defaultValue: 30 },
};

export function clampInt(value, min, max, fallback) {
  const num = Number(value);
  if (!Number.isFinite(num)) return fallback;
  return Math.max(min, Math.min(max, Math.round(num)));
}

export function computeTargetDimensions(srcWidth, srcHeight, maxWidth = 3840, maxHeight = 2160) {
  const w = Math.max(1, Math.round(srcWidth));
  const h = Math.max(1, Math.round(srcHeight));
  if (w <= maxWidth && h <= maxHeight) {
    return { width: w, height: h };
  }
  const scale = Math.min(maxWidth / w, maxHeight / h);
  return {
    width: Math.max(1, Math.round(w * scale)),
    height: Math.max(1, Math.round(h * scale)),
  };
}

export function buildPreviewBrandStylePayload(input = {}) {
  const align = input.infoAlign === 'center' ? 'center' : 'left';
  const payload = {
    type: 'PREVIEW_BRAND_STYLE',
    logo_height_dp: clampInt(
      input.logoHeightDp,
      STYLE_LIMITS.logoHeightDp.min,
      STYLE_LIMITS.logoHeightDp.max,
      STYLE_LIMITS.logoHeightDp.defaultValue
    ),
    title_font_size_sp: clampInt(
      input.titleFontSizeSp,
      STYLE_LIMITS.titleFontSizeSp.min,
      STYLE_LIMITS.titleFontSizeSp.max,
      STYLE_LIMITS.titleFontSizeSp.defaultValue
    ),
    time_font_size_sp: clampInt(
      input.timeFontSizeSp,
      STYLE_LIMITS.timeFontSizeSp.min,
      STYLE_LIMITS.timeFontSizeSp.max,
      STYLE_LIMITS.timeFontSizeSp.defaultValue
    ),
    date_font_size_sp: clampInt(
      input.dateFontSizeSp,
      STYLE_LIMITS.dateFontSizeSp.min,
      STYLE_LIMITS.dateFontSizeSp.max,
      STYLE_LIMITS.dateFontSizeSp.defaultValue
    ),
    room_font_size_sp: clampInt(
      input.roomFontSizeSp,
      STYLE_LIMITS.roomFontSizeSp.min,
      STYLE_LIMITS.roomFontSizeSp.max,
      STYLE_LIMITS.roomFontSizeSp.defaultValue
    ),
    info_align: align,
    panel_width_pct: clampInt(
      input.panelWidthPct,
      STYLE_LIMITS.panelWidthPct.min,
      STYLE_LIMITS.panelWidthPct.max,
      STYLE_LIMITS.panelWidthPct.defaultValue
    ),
    panel_margin_top_dp: clampInt(
      input.panelMarginTopDp,
      STYLE_LIMITS.panelMarginTopDp.min,
      STYLE_LIMITS.panelMarginTopDp.max,
      STYLE_LIMITS.panelMarginTopDp.defaultValue
    ),
    panel_margin_bottom_dp: clampInt(
      input.panelMarginBottomDp,
      STYLE_LIMITS.panelMarginBottomDp.min,
      STYLE_LIMITS.panelMarginBottomDp.max,
      STYLE_LIMITS.panelMarginBottomDp.defaultValue
    ),
    panel_margin_left_dp: clampInt(
      input.panelMarginLeftDp,
      STYLE_LIMITS.panelMarginLeftDp.min,
      STYLE_LIMITS.panelMarginLeftDp.max,
      STYLE_LIMITS.panelMarginLeftDp.defaultValue
    ),
    panel_margin_right_dp: clampInt(
      input.panelMarginRightDp,
      STYLE_LIMITS.panelMarginRightDp.min,
      STYLE_LIMITS.panelMarginRightDp.max,
      STYLE_LIMITS.panelMarginRightDp.defaultValue
    ),
    panel_bg_opacity_pct: clampInt(
      input.panelBgOpacityPct,
      STYLE_LIMITS.panelBgOpacityPct.min,
      STYLE_LIMITS.panelBgOpacityPct.max,
      STYLE_LIMITS.panelBgOpacityPct.defaultValue
    ),
    qr_size_dp: clampInt(
      input.qrSizeDp,
      STYLE_LIMITS.qrSizeDp.min,
      STYLE_LIMITS.qrSizeDp.max,
      STYLE_LIMITS.qrSizeDp.defaultValue
    ),
    qr_show_text: !(input.qrShowText === false || input.qrShowText === 'false'),
  };
  if (Number.isFinite(Number(input.configVersion))) {
    payload.config_version = Math.round(Number(input.configVersion));
  }
  if (typeof input.clientId === 'string' && input.clientId.trim().length > 0) {
    payload.client_id = input.clientId.trim();
  }
  return payload;
}

export function createTrailingThrottle(
  intervalMs,
  fn,
  nowFn = () => Date.now(),
  setTimer = (cb, ms) => setTimeout(cb, ms),
  clearTimer = (id) => clearTimeout(id)
) {
  let lastInvoke = 0;
  let timerId = null;
  let pendingArgs = null;

  const throttled = (...args) => {
    const now = nowFn();
    const elapsed = now - lastInvoke;
    if (lastInvoke === 0 || elapsed >= intervalMs) {
      if (timerId !== null) {
        clearTimer(timerId);
        timerId = null;
      }
      pendingArgs = null;
      lastInvoke = now;
      fn(...args);
    } else {
      pendingArgs = args;
      if (timerId === null) {
        const remaining = Math.max(0, intervalMs - elapsed);
        timerId = setTimer(() => {
          timerId = null;
          lastInvoke = nowFn();
          const finalArgs = pendingArgs;
          pendingArgs = null;
          if (finalArgs) {
            fn(...finalArgs);
          }
        }, remaining);
      }
    }
  };

  throttled.cancel = () => {
    if (timerId !== null) {
      clearTimer(timerId);
      timerId = null;
    }
    pendingArgs = null;
  };

  return throttled;
}

export function buildBackupImportUrl(keepRoomName, fullRestore = false) {
  const base = `/api/v1/backup/import?keep_room_name=${keepRoomName ? 'true' : 'false'}`;
  return fullRestore ? `${base}&full_restore=true` : base;
}

export function buildCustomBroadcastPatch(rawValue) {
  const trimmed = typeof rawValue === 'string' ? rawValue.trim() : '';
  if (!trimmed) {
    return { room: { custom_broadcast_name: null, clear_custom_broadcast_name: true } };
  }
  return { room: { custom_broadcast_name: trimmed } };
}

export function isValidStaticPin(pin) {
  return typeof pin === 'string' && /^[0-9]{4}$/.test(pin);
}

export function shouldRefreshConfigForSnapshot(currentVersion, snapshotVersion) {
  const nextVer = Number(snapshotVersion);
  if (!Number.isFinite(nextVer)) return false;
  if (currentVersion === null || currentVersion === undefined) return true;
  return nextVer > Number(currentVersion);
}

export function formatBytes(bytes) {
  if (!Number.isFinite(bytes) || bytes < 1024) {
    return `${Math.max(0, Math.round(bytes || 0))} B`;
  }
  if (bytes < 1024 * 1024) {
    return `${(bytes / 1024).toFixed(1)} KB`;
  }
  return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
}

export function buildAuthHeaders({ authToken = '', pairingToken = '', extra = {} } = {}) {
  const headers = { ...extra };
  if (typeof authToken === 'string' && authToken.trim().length > 0) {
    headers['Authorization'] = `Bearer ${authToken.trim()}`;
  }
  if (typeof pairingToken === 'string' && pairingToken.trim().length > 0) {
    headers['X-QuickScreen-Pairing-Token'] = pairingToken.trim();
  }
  return headers;
}

export function buildWsAuthMessage({ authToken = '', pairingToken = '' } = {}) {
  const tok = typeof authToken === 'string' ? authToken.trim() : '';
  const pair = typeof pairingToken === 'string' ? pairingToken.trim() : '';
  if (!tok && !pair) return null;
  const msg = { type: 'AUTH' };
  if (tok) msg.token = tok;
  if (pair) msg.pairing_token = pair;
  return msg;
}

export function formatVerificationCode(code) {
  const digits = String(code || '').replace(/\s+/g, '');
  if (digits.length === 6) {
    return `${digits.slice(0, 3)} ${digits.slice(3)}`;
  }
  return digits || '------';
}

export function formatPairingRemaining(expiresAtMs, nowMs = Date.now()) {
  const remainingSec = Math.max(0, Math.ceil((Number(expiresAtMs) - Number(nowMs)) / 1000));
  if (remainingSec <= 0) return '已过期';
  if (remainingSec < 60) return `剩余 ${remainingSec} 秒`;
  const mins = Math.floor(remainingSec / 60);
  const secs = remainingSec % 60;
  return secs > 0 ? `剩余 ${mins} 分 ${secs} 秒` : `剩余 ${mins} 分钟`;
}

export function formatApkUploadFeedback(httpStatus, payload = {}) {
  if (httpStatus >= 200 && httpStatus < 300) {
    const versionPart = payload?.version_code ? `（versionCode ${payload.version_code}）` : '';
    return {
      ok: true,
      stage: payload?.stage || 'awaiting_tv_confirm',
      message: `阶段 3/3：预检通过${versionPart}，已通知电视拉起系统安装器，请在电视端确认安装。`,
    };
  }
  const code = payload?.error_code || '';
  const rawErr = payload?.error || `HTTP ${httpStatus}`;
  const codeLabels = {
    VERSION_DOWNGRADE: '禁止降级安装',
    VERSION_SAME: '安装包版本号与当前版本相同',
    SIGNATURE_MISMATCH: '签名证书与当前已安装版本不一致',
    SIGNATURE_MISSING: '缺少 APK Signature Scheme v2/v3 签名',
    PACKAGE_MISMATCH: '安装包名不匹配',
    PAIRING_REQUIRED: '受管模式下需先完成电视配对授权',
  };
  const reasonPrefix = codeLabels[code] ? `${codeLabels[code]}：` : '';
  return {
    ok: false,
    stage: payload?.stage || 'precheck_failed',
    errorCode: code || null,
    message: `阶段 2/3 预检失败（${reasonPrefix}${rawErr}）`,
  };
}

export function formatCastStatusLabel(snap = {}) {
  const caster = snap.active_caster || '设备';
  const fgSuffix = snap.app_in_foreground === false ? '（电视后台）' : '';
  if (snap.cast_state === 'RECONNECT_GRACE') {
    const sec = Number.isFinite(Number(snap.grace_remaining_sec)) ? Math.max(0, Math.round(Number(snap.grace_remaining_sec))) : 0;
    return `${caster} · 断线保活 ${sec}s${fgSuffix}`;
  }
  if ((snap.cast_state === 'CASTING_QSD' || snap.cast_state === 'CASTING_AP_MIRROR') && snap.has_first_frame === false) {
    return `${caster} · 等待首帧${fgSuffix}`;
  }
  return `${caster} · ${snap.active_mode || snap.cast_state}${fgSuffix}`;
}
