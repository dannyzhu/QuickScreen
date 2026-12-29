import { isHeic, prepareHeic } from './heic.mjs';
import {
  STYLE_LIMITS,
  buildAuthHeaders,
  buildBackupImportUrl,
  buildCustomBroadcastPatch,
  buildPreviewBrandStylePayload,
  buildWsAuthMessage,
  computeTargetDimensions,
  createTrailingThrottle,
  formatApkUploadFeedback,
  formatBytes,
  discoveryView,
  formatCastStatusLabel,
  formatPairingRemaining,
  formatVerificationCode,
  isValidStaticPin,
  shouldRefreshConfigForSnapshot,
} from './client-logic.mjs';

const TOKEN_KEY = 'quickscreen_admin_token';
const PAIRING_TOKEN_KEY = 'quickscreen_pairing_token';
const CLIENT_ID = `tab-${Math.random().toString(36).slice(2, 10)}`;

let authToken = localStorage.getItem(TOKEN_KEY) || '';
let pairingToken = sessionStorage.getItem(PAIRING_TOKEN_KEY) || '';
let managedPairingRequired = false;
let pairingAuthorized = true;
let activePairingSession = null;
let pendingPairingRequest = null;
let pairingPollTimer = null;

let currentConfig = null;
let currentBroadcastName = 'QuickScreen TV';
let adminPasswordSet = false;
let lastKnownConfigVersion = null;
let pendingAppliedVersion = null;
let lastFailedPatch = null;
let lastSnapshot = null;

let ws = null;
let wsReconnectTimer = null;
let wsIntentionalClose = false;
let syncInFlight = false;

let maxWallpaperWidth = 3840;
let maxWallpaperHeight = 2160;

const $ = (id) => document.getElementById(id);

function showToast(msg) {
  const el = $('toast');
  el.textContent = msg;
  el.classList.remove('hidden');
  clearTimeout(showToast._timer);
  showToast._timer = setTimeout(() => el.classList.add('hidden'), 2400);
}

function setSaveStatus(state, message = '') {
  const textEl = $('save-status-text');
  const retryBtn = $('btn-retry-save');
  textEl.classList.remove('is-error', 'is-ok');
  retryBtn.classList.add('hidden');

  if (state === 'previewing') {
    textEl.textContent = '预览中…';
  } else if (state === 'saving') {
    textEl.textContent = '保存中…';
  } else if (state === 'saved') {
    textEl.textContent = '已保存';
    textEl.classList.add('is-ok');
  } else if (state === 'applied') {
    textEl.textContent = '大屏已应用';
    textEl.classList.add('is-ok');
  } else if (state === 'error') {
    textEl.textContent = message ? `保存失败：${message}` : '保存失败';
    textEl.classList.add('is-error');
    if (lastFailedPatch) {
      retryBtn.classList.remove('hidden');
    }
  } else {
    textEl.textContent = message || '就绪';
  }
}

function showConfirmDialog(title, message, confirmLabel = '确认执行') {
  return new Promise((resolve) => {
    const modal = $('confirm-modal');
    $('confirm-title').textContent = title;
    $('confirm-message').textContent = message;
    $('btn-confirm-ok').textContent = confirmLabel;
    modal.classList.remove('hidden');

    const okBtn = $('btn-confirm-ok');
    const cancelBtn = $('btn-confirm-cancel');
    const cleanup = (result) => {
      modal.classList.add('hidden');
      okBtn.removeEventListener('click', onOk);
      cancelBtn.removeEventListener('click', onCancel);
      document.removeEventListener('keydown', onKeyDown);
      resolve(result);
    };
    const onOk = () => cleanup(true);
    const onCancel = () => cleanup(false);
    const onKeyDown = (ev) => {
      if (ev.key === 'Escape') cleanup(false);
    };
    okBtn.addEventListener('click', onOk);
    cancelBtn.addEventListener('click', onCancel);
    document.addEventListener('keydown', onKeyDown);
    cancelBtn.focus();
  });
}

function authHeaders(extra = {}) {
  return buildAuthHeaders({ authToken, pairingToken, extra });
}

function setPairingToken(nextToken, session = null) {
  pairingToken = typeof nextToken === 'string' ? nextToken.trim() : '';
  if (pairingToken) {
    sessionStorage.setItem(PAIRING_TOKEN_KEY, pairingToken);
  } else {
    sessionStorage.removeItem(PAIRING_TOKEN_KEY);
  }
  activePairingSession = session;
}

function stopPairingPolling() {
  if (pairingPollTimer !== null) {
    clearTimeout(pairingPollTimer);
    pairingPollTimer = null;
  }
  pendingPairingRequest = null;
}

function renderManagedPairingUi() {
  const banner = $('pairing-banner');
  const statusText = $('pairing-status-text');
  const requestBox = $('pairing-request-box');
  const pendingBox = $('pairing-pending-box');
  const authorizedBox = $('pairing-authorized-box');
  const sessionsWrap = $('pairing-sessions-wrap');

  const needsPairing = managedPairingRequired && !pairingAuthorized;
  banner.classList.toggle('hidden', !needsPairing);

  if (!managedPairingRequired) {
    statusText.textContent = '当前处于普通家庭模式，无需配对授权即可直接管理。';
    requestBox.classList.add('hidden');
    pendingBox.classList.add('hidden');
    authorizedBox.classList.add('hidden');
    sessionsWrap.classList.add('hidden');
    return;
  }

  if (pairingAuthorized && activePairingSession) {
    statusText.textContent = '当前浏览器已获得电视本机受管配对授权，可修改配置与实时预览。';
    requestBox.classList.add('hidden');
    pendingBox.classList.add('hidden');
    authorizedBox.classList.remove('hidden');
    const expireTime = new Date(activePairingSession.expires_at_ms).toLocaleTimeString([], {
      hour: '2-digit',
      minute: '2-digit',
    });
    const remaining = formatPairingRemaining(activePairingSession.expires_at_ms);
    $('pairing-session-info').textContent =
      `已授权：${activePairingSession.client_label} (${activePairingSession.remote_address}) · 有效期至 ${expireTime}（${remaining}）`;
    return;
  }

  if (pairingAuthorized && !activePairingSession) {
    statusText.textContent = '当前受管模式已由本机策略放行。';
    requestBox.classList.add('hidden');
    pendingBox.classList.add('hidden');
    authorizedBox.classList.add('hidden');
    return;
  }

  // Managed mode required & NOT authorized
  statusText.textContent = '受管模式已开启：当前浏览器需经电视本机确认授权后才能修改配置或推送实时预览。';
  authorizedBox.classList.add('hidden');
  sessionsWrap.classList.add('hidden');

  if (pendingPairingRequest) {
    requestBox.classList.add('hidden');
    pendingBox.classList.remove('hidden');
    $('pairing-verification-code').textContent = formatVerificationCode(pendingPairingRequest.verification_code);
    $('pairing-pending-expiry').textContent = `等待电视本机确认（${formatPairingRemaining(pendingPairingRequest.expires_at_ms)}）…`;
  } else {
    requestBox.classList.remove('hidden');
    pendingBox.classList.add('hidden');
  }
}

function applyPairingStateFromPayload(payload) {
  if (!payload || typeof payload !== 'object') return;
  if (typeof payload.managed_pairing_required === 'boolean') {
    managedPairingRequired = payload.managed_pairing_required;
  }
  if (typeof payload.pairing_authorized === 'boolean') {
    pairingAuthorized = payload.pairing_authorized;
  }
  if ('pairing_session' in payload) {
    activePairingSession = payload.pairing_session || null;
  }
  if (managedPairingRequired && !pairingAuthorized && pairingToken) {
    setPairingToken('', null);
  }
  renderManagedPairingUi();
}

async function refreshPairingSessions() {
  const listEl = $('pairing-sessions-list');
  const wrapEl = $('pairing-sessions-wrap');
  if (!managedPairingRequired || !pairingAuthorized) {
    wrapEl.classList.add('hidden');
    return;
  }
  try {
    const data = await apiJson('/api/v1/pairing/sessions');
    const sessions = Array.isArray(data.sessions) ? data.sessions : [];
    listEl.innerHTML = '';
    if (!sessions.length) {
      wrapEl.classList.add('hidden');
      return;
    }
    wrapEl.classList.remove('hidden');
    for (const sess of sessions) {
      const li = document.createElement('li');
      li.className = 'wallpaper-item';

      const meta = document.createElement('div');
      meta.className = 'pairing-session-meta';
      const title = document.createElement('span');
      title.className = 'pairing-session-title';
      const isCurrent = activePairingSession && activePairingSession.session_id === sess.session_id;
      title.textContent = isCurrent ? `${sess.client_label}（当前会话）` : sess.client_label;
      const sub = document.createElement('span');
      sub.className = 'pairing-session-sub';
      sub.textContent = `${sess.remote_address} · ${formatPairingRemaining(sess.expires_at_ms)}`;
      meta.append(title, sub);

      const revokeBtn = document.createElement('button');
      revokeBtn.type = 'button';
      revokeBtn.className = 'btn btn-danger btn-xs';
      revokeBtn.textContent = '撤销';
      revokeBtn.onclick = () => revokePairingSession(sess.session_id);

      li.append(meta, revokeBtn);
      listEl.appendChild(li);
    }
  } catch {
    wrapEl.classList.add('hidden');
  }
}

async function revokePairingSession(sessionId) {
  try {
    await apiJson(`/api/v1/pairing/sessions/${encodeURIComponent(sessionId)}`, { method: 'DELETE' });
    if (activePairingSession && activePairingSession.session_id === sessionId) {
      setPairingToken('', null);
      pairingAuthorized = !managedPairingRequired;
    }
    renderManagedPairingUi();
    showToast('已撤销该配对授权');
    await refreshPairingSessions();
  } catch (err) {
    showToast(`撤销失败：${err.message}`);
  }
}

async function startPairingRequest() {
  stopPairingPolling();
  const labelInput = $('input-pairing-client-label');
  const defaultLabel = navigator.userAgent?.includes('Mobile') ? '手机管理员浏览器' : '桌面管理员浏览器';
  const clientLabel = (labelInput?.value || '').trim() || defaultLabel;
  try {
    const req = await apiJson('/api/v1/pairing/request', {
      method: 'POST',
      body: JSON.stringify({ client_label: clientLabel }),
    });
    pendingPairingRequest = req;
    renderManagedPairingUi();
    showToast('已向电视发送配对申请，请在电视屏幕确认');
    pollPairingStatus();
  } catch (err) {
    showToast(`发起配对申请失败：${err.message}`);
  }
}

async function pollPairingStatus() {
  const currentReq = pendingPairingRequest;
  if (!currentReq) return;
  try {
    const data = await apiJson(`/api/v1/pairing/status/${encodeURIComponent(currentReq.request_id)}`, {
      headers: { 'X-QuickScreen-Pairing-Secret': currentReq.poll_secret },
    });
    if (pendingPairingRequest?.request_id !== currentReq.request_id) return;

    if (data.status === 'approved' && data.pairing_token) {
      stopPairingPolling();
      setPairingToken(data.pairing_token, data.session || null);
      pairingAuthorized = true;
      renderManagedPairingUi();
      showToast('电视已批准受管配对授权');
      if (ws && ws.readyState === WebSocket.OPEN) {
        const authMsg = buildWsAuthMessage({ authToken, pairingToken });
        if (authMsg) ws.send(JSON.stringify(authMsg));
      } else {
        connectWebSocket();
      }
      await refreshPairingSessions();
      return;
    }
    if (data.status === 'rejected') {
      stopPairingPolling();
      renderManagedPairingUi();
      showToast('电视端已拒绝本次配对授权');
      return;
    }
    if (data.status === 'expired' || data.status === 'not_found') {
      stopPairingPolling();
      renderManagedPairingUi();
      showToast('配对申请已超时，请重新发起');
      return;
    }
    // Still pending
    if (data.expires_at_ms) {
      currentReq.expires_at_ms = data.expires_at_ms;
    }
    renderManagedPairingUi();
    pairingPollTimer = setTimeout(pollPairingStatus, 1200);
  } catch {
    if (pendingPairingRequest?.request_id === currentReq.request_id) {
      pairingPollTimer = setTimeout(pollPairingStatus, 2000);
    }
  }
}

function openAuthGate(message) {
  localStorage.removeItem(TOKEN_KEY);
  authToken = '';
  closeWebSocketIntentionally();
  if (message) {
    $('auth-subtitle').textContent = message;
  }
  $('auth-gate').classList.remove('hidden');
  $('auth-password').focus();
}

async function apiJson(path, options = {}) {
  const res = await fetch(path, {
    ...options,
    headers: authHeaders({
      ...(options.body && !(options.body instanceof FormData) ? { 'Content-Type': 'application/json' } : {}),
      ...(options.headers || {}),
    }),
  });
  if (res.status === 401) {
    openAuthGate('管理员密码已启用或登录状态已失效，请重新验证。');
    throw new Error('需要管理员密码验证');
  }
  if (!res.ok) {
    let errMsg = `HTTP ${res.status}`;
    let errCode = null;
    try {
      const parsed = await res.json();
      if (parsed?.error) errMsg = parsed.error;
      if (parsed?.error_code) errCode = parsed.error_code;
    } catch {
      const errText = await res.text().catch(() => '');
      if (errText) errMsg = errText;
    }
    if (res.status === 403 && errCode === 'PAIRING_REQUIRED') {
      managedPairingRequired = true;
      pairingAuthorized = false;
      setPairingToken('', null);
      renderManagedPairingUi();
    }
    const error = new Error(errMsg);
    error.errorCode = errCode;
    throw error;
  }
  return res.json();
}

function getSelectedQrShowText() {
  const activeBtn = document.querySelector('#qr-text-segment .seg-btn.active');
  if (activeBtn && 'qrText' in activeBtn.dataset) {
    return activeBtn.dataset.qrText !== 'false';
  }
  return currentConfig?.display?.qr_show_text !== false;
}

function sendPreviewNow() {
  if (!ws || ws.readyState !== WebSocket.OPEN) return;
  const payload = buildPreviewBrandStylePayload({
    logoHeightDp: $('slider-logo-height').value,
    titleFontSizeSp: $('slider-title-size').value,
    timeFontSizeSp: $('slider-time-size').value,
    dateFontSizeSp: $('slider-date-size').value,
    roomFontSizeSp: $('slider-room-size').value,
    infoAlign: currentConfig?.display?.info_align || 'left',
    panelWidthPct: $('slider-panel-width').value,
    panelMarginTopDp: $('slider-panel-top').value,
    panelMarginBottomDp: $('slider-panel-bottom').value,
    panelMarginLeftDp: $('slider-panel-left').value,
    panelMarginRightDp: $('slider-panel-right').value,
    panelBgOpacityPct: $('slider-panel-opacity').value,
    qrSizeDp: $('slider-qr-size').value,
    qrShowText: getSelectedQrShowText(),
    configVersion: lastKnownConfigVersion,
    clientId: CLIENT_ID,
  });
  ws.send(JSON.stringify(payload));
  setSaveStatus('previewing');
}

const sendPreviewThrottled = createTrailingThrottle(33, sendPreviewNow);

async function patchConfig(patch, { silentSuccess = false } = {}) {
  sendPreviewThrottled.cancel();
  setSaveStatus('saving');
  try {
    const data = await apiJson('/api/v1/config', {
      method: 'PATCH',
      body: JSON.stringify(patch),
    });
    lastFailedPatch = null;
    applyConfigResponse(data, { preserveFocused: false });
    pendingAppliedVersion = data.config_version;
    setSaveStatus('saved');
    if (!silentSuccess) {
      showToast('配置已保存');
    }
    return data;
  } catch (err) {
    lastFailedPatch = patch;
    setSaveStatus('error', err.message || '网络异常');
    showToast(`保存失败：${err.message || '请重试'}`);
    return null;
  }
}

function closeWebSocketIntentionally() {
  clearTimeout(wsReconnectTimer);
  wsReconnectTimer = null;
  if (ws) {
    wsIntentionalClose = true;
    try {
      ws.close(1000, 'client_closed');
    } catch {
      // ignore close errors
    }
    ws = null;
  }
}

function scheduleWsReconnect() {
  clearTimeout(wsReconnectTimer);
  wsReconnectTimer = setTimeout(() => {
    wsReconnectTimer = null;
    connectWebSocket();
  }, 2000);
}

function connectWebSocket() {
  closeWebSocketIntentionally();
  wsIntentionalClose = false;
  const proto = location.protocol === 'https:' ? 'wss:' : 'ws:';
  // Never pass auth token in URL query string; authenticate via initial AUTH message
  const socket = new WebSocket(`${proto}//${location.host}/ws/v1/events`);
  ws = socket;

  socket.onopen = () => {
    if (ws !== socket) return;
    const authMsg = buildWsAuthMessage({ authToken, pairingToken });
    if (authMsg) {
      socket.send(JSON.stringify(authMsg));
    }
    const pill = $('ws-pill');
    pill.textContent = '实时同步中';
    pill.className = 'pill pill-ok';
  };

  socket.onclose = async (ev) => {
    if (ws !== socket) return;
    ws = null;
    const pill = $('ws-pill');
    if (wsIntentionalClose) {
      pill.textContent = '已断开';
      pill.className = 'pill pill-warn';
      return;
    }

    // 1008 Policy Violation -> server revoked auth or pairing session
    if (ev.code === 1008) {
      pill.textContent = '授权已变更';
      pill.className = 'pill pill-warn';
      try {
        const boot = await fetch('/api/v1/bootstrap', { headers: authHeaders() }).then((r) => r.json());
        applyPairingStateFromPayload(boot);
        if (boot.managed_pairing_required && !boot.pairing_authorized) {
          setPairingToken('', null);
          renderManagedPairingUi();
          showToast('受管配对授权已失效或被撤销，请重新配对');
          scheduleWsReconnect();
          return;
        }
        if (boot.auth_required) {
          openAuthGate('管理员密码已更新或会话已失效，请重新验证密码。');
          return;
        }
        // Password was cleared -> reconnect cleanly without token
        localStorage.removeItem(TOKEN_KEY);
        authToken = '';
        scheduleWsReconnect();
        return;
      } catch {
        openAuthGate('会话已失效，请重新验证管理员密码。');
        return;
      }
    }

    pill.textContent = '重连中…';
    pill.className = 'pill pill-warn';
    scheduleWsReconnect();
  };

  socket.onmessage = (ev) => {
    if (ws !== socket) return;
    try {
      const msg = JSON.parse(ev.data);
      if (msg.type === 'STATE_SNAPSHOT') {
        handleStateSnapshot(msg);
      } else if (msg.type === 'PAIRING_REVOKED' || msg.type === 'PAIRING_REQUIRED') {
        setPairingToken('', null);
        managedPairingRequired = true;
        pairingAuthorized = false;
        renderManagedPairingUi();
        showToast(msg.error || '受管配对授权已失效');
      } else if (msg.type === 'PREVIEW_REJECTED') {
        setSaveStatus('error', msg.error || '受管模式需配对授权');
        showToast(msg.error || '请先完成电视本机配对授权');
      }
    } catch {
      // ignore malformed frames
    }
  };
}

async function handleStateSnapshot(snap) {
  lastSnapshot = snap;
  updateCastSnapshot(snap);
  applyPairingStateFromPayload(snap);

  if (
    pendingAppliedVersion !== null &&
    Number.isFinite(Number(snap.config_version)) &&
    Number(snap.config_version) >= pendingAppliedVersion
  ) {
    pendingAppliedVersion = null;
    setSaveStatus('applied');
  }

  if (shouldRefreshConfigForSnapshot(lastKnownConfigVersion, snap.config_version) && !syncInFlight) {
    syncInFlight = true;
    try {
      const data = await apiJson('/api/v1/config');
      applyConfigResponse(data, { preserveFocused: true });
    } catch {
      // 401 handler or transient network failure handled gracefully
    } finally {
      syncInFlight = false;
    }
  }
}

function updateCastSnapshot(snap) {
  if (snap.quick_code) {
    $('quick-code-badge').textContent = `快连码: ${snap.quick_code}`;
  } else if (snap.lan_ip && snap.control_port) {
    $('quick-code-badge').textContent = `直连: ${snap.lan_ip}:${snap.control_port}`;
  }
  const bar = $('active-cast-bar');
  if (snap.cast_state && snap.cast_state !== 'IDLE') {
    bar.classList.remove('hidden');
    $('active-cast-label').textContent = formatCastStatusLabel(snap);
  } else {
    bar.classList.add('hidden');
  }
}

function setInputValueIfNotFocused(id, value, preserveFocused) {
  const el = $(id);
  if (!el) return;
  if (preserveFocused && document.activeElement === el) {
    return;
  }
  el.value = value;
}

function setCheckboxIfNotFocused(id, checked, preserveFocused) {
  const el = $(id);
  if (!el) return;
  if (preserveFocused && document.activeElement === el) {
    return;
  }
  el.checked = Boolean(checked);
}

function updatePinControlVisibility(pinEnabled, pinMode) {
  const modeControls = $('pin-mode-controls');
  const staticField = $('pin-static-field');
  if (!pinEnabled) {
    modeControls.classList.add('hidden');
    staticField.classList.add('hidden');
    $('pin-error').classList.add('hidden');
  } else {
    modeControls.classList.remove('hidden');
    if (pinMode === 'static') {
      staticField.classList.remove('hidden');
    } else {
      staticField.classList.add('hidden');
      $('pin-error').classList.add('hidden');
    }
  }
}

function applyConfigResponse(data, { preserveFocused = false } = {}) {
  if (!data || !data.config) return;
  if (Number.isFinite(Number(data.config_version))) {
    lastKnownConfigVersion = Number(data.config_version);
  }
  if (typeof data.broadcast_name === 'string') {
    currentBroadcastName = data.broadcast_name;
  }
  if (typeof data.admin_password_set === 'boolean') {
    adminPasswordSet = data.admin_password_set;
  }
  if (data.recovery_warning) {
    const banner = $('recovery-banner');
    banner.textContent = data.recovery_warning;
    banner.classList.remove('hidden');
  } else {
    $('recovery-banner').classList.add('hidden');
  }
  applyConfigToUi(data.config, { preserveFocused });
}

function applyConfigToUi(cfg, { preserveFocused = false } = {}) {
  currentConfig = cfg;
  $('top-room-name').textContent = cfg.room.room_name;
  const resolved = cfg.room.custom_broadcast_name || currentBroadcastName || cfg.room.room_name;
  $('resolved-broadcast-name').textContent = resolved;

  // Room & Alignment
  setInputValueIfNotFocused('input-room-name', cfg.room.room_name, preserveFocused);
  setInputValueIfNotFocused('slider-room-size', cfg.room.room_font_size_sp, preserveFocused);
  $('val-room-size').textContent = `${$('slider-room-size').value} sp`;
  setInputValueIfNotFocused('input-custom-broadcast', cfg.room.custom_broadcast_name || '', preserveFocused);
  setSegmentActive('align-segment', 'align', cfg.display.info_align);

  // Brand
  setCheckboxIfNotFocused('toggle-logo-visible', cfg.brand.logo_visible, preserveFocused);
  setInputValueIfNotFocused('slider-logo-height', cfg.brand.logo_height_dp, preserveFocused);
  $('val-logo-height').textContent = `${$('slider-logo-height').value} dp`;
  setInputValueIfNotFocused('input-company-name', cfg.brand.company_name, preserveFocused);
  setInputValueIfNotFocused('slider-title-size', cfg.brand.title_font_size_sp, preserveFocused);
  $('val-title-size').textContent = `${$('slider-title-size').value} sp`;

  const hasLogo = Boolean(cfg.brand.logo_file);
  const delLogoBtn = $('btn-delete-logo');
  delLogoBtn.disabled = !hasLogo;
  delLogoBtn.setAttribute('aria-disabled', String(!hasLogo));

  if (hasLogo) {
    const fileName = cfg.brand.logo_file.replace(/^media\//, '');
    $('logo-preview').src = `/media/${encodeURIComponent(fileName)}?t=${Date.now()}`;
    $('logo-preview').classList.remove('hidden');
    $('logo-placeholder').classList.add('hidden');
  } else {
    $('logo-preview').classList.add('hidden');
    $('logo-placeholder').classList.remove('hidden');
  }

  // Right-panel layout & opacity
  setInputValueIfNotFocused(
    'slider-panel-width',
    cfg.display.panel_width_pct ?? STYLE_LIMITS.panelWidthPct.defaultValue,
    preserveFocused
  );
  $('val-panel-width').textContent = `${$('slider-panel-width').value}%`;
  setInputValueIfNotFocused(
    'slider-panel-opacity',
    cfg.display.panel_bg_opacity_pct ?? STYLE_LIMITS.panelBgOpacityPct.defaultValue,
    preserveFocused
  );
  $('val-panel-opacity').textContent = `${$('slider-panel-opacity').value}%`;
  setInputValueIfNotFocused(
    'slider-panel-top',
    cfg.display.panel_margin_top_dp ?? STYLE_LIMITS.panelMarginTopDp.defaultValue,
    preserveFocused
  );
  $('val-panel-top').textContent = `${$('slider-panel-top').value} dp`;
  setInputValueIfNotFocused(
    'slider-panel-bottom',
    cfg.display.panel_margin_bottom_dp ?? STYLE_LIMITS.panelMarginBottomDp.defaultValue,
    preserveFocused
  );
  $('val-panel-bottom').textContent = `${$('slider-panel-bottom').value} dp`;
  setInputValueIfNotFocused(
    'slider-panel-left',
    cfg.display.panel_margin_left_dp ?? STYLE_LIMITS.panelMarginLeftDp.defaultValue,
    preserveFocused
  );
  $('val-panel-left').textContent = `${$('slider-panel-left').value} dp`;
  setInputValueIfNotFocused(
    'slider-panel-right',
    cfg.display.panel_margin_right_dp ?? STYLE_LIMITS.panelMarginRightDp.defaultValue,
    preserveFocused
  );
  $('val-panel-right').textContent = `${$('slider-panel-right').value} dp`;

  // Bottom-left QR style
  setInputValueIfNotFocused('slider-loading-scale', cfg.display.loading_scale_pct ?? 50, preserveFocused);
  $('val-loading-scale').textContent = $('slider-loading-scale').value + '%';
  const hideQr = Boolean(cfg.security.hide_standby_qr);
  setCheckboxIfNotFocused('toggle-brand-show-qr', !hideQr, preserveFocused);
  const qrShowText = cfg.display.qr_show_text !== false;
  setSegmentActive('qr-text-segment', 'qrText', String(qrShowText));
  setInputValueIfNotFocused(
    'slider-qr-size',
    cfg.display.qr_size_dp ?? STYLE_LIMITS.qrSizeDp.defaultValue,
    preserveFocused
  );
  $('val-qr-size').textContent = `${$('slider-qr-size').value} dp`;

  // Clock / Display
  setCheckboxIfNotFocused('toggle-clock-24h', cfg.display.clock_24h, preserveFocused);
  setInputValueIfNotFocused('slider-time-size', cfg.display.time_font_size_sp, preserveFocused);
  $('val-time-size').textContent = `${$('slider-time-size').value} sp`;
  setCheckboxIfNotFocused('toggle-show-date', cfg.display.show_date, preserveFocused);
  setInputValueIfNotFocused('slider-date-size', cfg.display.date_font_size_sp, preserveFocused);
  $('val-date-size').textContent = `${$('slider-date-size').value} sp`;
  setCheckboxIfNotFocused('toggle-wifi-hint', cfg.display.show_wifi_hint, preserveFocused);
  setInputValueIfNotFocused('input-wifi-ssid', cfg.display.wifi_ssid || '', preserveFocused);
  setInputValueIfNotFocused('input-wifi-pass', cfg.display.wifi_password || '', preserveFocused);
  setCheckboxIfNotFocused('toggle-quick-code', cfg.display.show_quick_code, preserveFocused);
  setInputValueIfNotFocused('input-welcome-notice', cfg.display.welcome_notice || '', preserveFocused);

  // Layout & Wallpapers
  document.querySelectorAll('#layout-grid .layout-card').forEach((btn) => {
    const active = btn.dataset.layout === cfg.display.layout;
    btn.classList.toggle('active', active);
    btn.setAttribute('aria-checked', String(active));
  });
  setSegmentActive('theme-segment', 'theme', cfg.display.card_theme);
  setInputValueIfNotFocused('select-fit-mode', cfg.wallpapers.fit_mode, preserveFocused);
  setInputValueIfNotFocused('input-interval-sec', cfg.wallpapers.interval_sec, preserveFocused);
  setCheckboxIfNotFocused('toggle-wallpaper-motion', cfg.wallpapers.dynamic_motion !== false, preserveFocused);
  setCheckboxIfNotFocused('toggle-wallpaper-hdr', cfg.wallpapers.hdr_enabled !== false, preserveFocused);
  setCheckboxIfNotFocused('toggle-wallpaper-uhd', cfg.wallpapers.uhd_decode !== false, preserveFocused);
  renderWallpapers(cfg.wallpapers.items || []);

  // Security
  setCheckboxIfNotFocused('toggle-pin-enabled', cfg.security.cast_pin_enabled, preserveFocused);
  setInputValueIfNotFocused('select-pin-mode', cfg.security.cast_pin_mode, preserveFocused);
  setInputValueIfNotFocused('input-pin-static', cfg.security.cast_pin_static, preserveFocused);
  updatePinControlVisibility(cfg.security.cast_pin_enabled, cfg.security.cast_pin_mode);
  setSegmentActive('preempt-segment', 'preempt', cfg.security.preemption_policy);
  setCheckboxIfNotFocused('toggle-hide-qr', cfg.security.hide_standby_qr, preserveFocused);
  setCheckboxIfNotFocused('toggle-diagnostics-enabled', Boolean(cfg.security.diagnostics_enabled), preserveFocused);
  setCheckboxIfNotFocused('toggle-managed-pairing', Boolean(cfg.security.managed_pairing_required), preserveFocused);

  const clearPassBtn = $('btn-clear-admin-pass');
  clearPassBtn.disabled = !adminPasswordSet;
  clearPassBtn.setAttribute('aria-disabled', String(!adminPasswordSet));
  $('open-admin-notice').classList.toggle('hidden', adminPasswordSet);

  // System
  $('airplay-mirror-card').hidden = !cfg.system.airplay_resolution;
  for (const key of ['airplay_resolution', 'airplay_fps']) $(key).value = cfg.system[key] || 'auto';
  const mode = cfg.system.discovery_mode;
  $('discovery-card').hidden = !mode;
  setSegmentActive('discovery-mode', 'mode', mode);
  $('discovery-help').textContent = ({
    auto: '默认广播 IPv4 和可用的 IPv6。Wi-Fi 上曾收到外部组播、随后持续失联时，暂时退回 IPv4。',
    prefer_ipv4: '先广播 IPv4，外部组播持续稳定 20 秒后再加入 IPv6。',
    ipv4_only: '仅在 QuickScreen 的发现广播中使用 IPv4，不修改电视系统网络设置。',
  })[mode] || '';
  refreshDiscovery();
  setCheckboxIfNotFocused('toggle-autostart', cfg.system.auto_start_on_boot, preserveFocused);
  setCheckboxIfNotFocused('toggle-keep-screen', cfg.system.keep_screen_on, preserveFocused);
  setCheckboxIfNotFocused('toggle-oled-shift', cfg.system.oled_pixel_shift, preserveFocused);
  setCheckboxIfNotFocused('toggle-diagnostics-hud', Boolean(cfg.system.show_diagnostics_hud), preserveFocused);
}

function setSegmentActive(containerId, attr, value) {
  document.querySelectorAll(`#${containerId} .seg-btn`).forEach((btn) => {
    const active = btn.dataset[attr] === value;
    btn.classList.toggle('active', active);
    btn.setAttribute('aria-checked', String(active));
  });
}

let discoveryTimer;
let discoveryRequest;
async function refreshDiscovery() {
  clearTimeout(discoveryTimer);
  discoveryRequest?.abort();
  if ($('tab-system').hidden || $('discovery-card').hidden || document.hidden ||
      !$('auth-gate').classList.contains('hidden') || !currentConfig) return;
  const request = discoveryRequest = new AbortController();
  const timer = setTimeout(() => request.abort(), 4000);
  try {
    const data = await apiJson('/api/v1/discovery', { signal: request.signal });
    if (request !== discoveryRequest) return;
    const view = discoveryView(data, currentConfig.system.discovery_mode);
    for (const [key, value] of Object.entries(view)) {
      if (key !== 'warning') $('discovery-' + key).textContent = value;
    }
    $('discovery-grid').hidden = false;
    $('discovery-card').classList.toggle('warning', view.warning);
  } catch {
    if (request !== discoveryRequest) return;
    $('discovery-grid').hidden = true;
    $('discovery-hint').textContent = '暂时无法读取电视状态，将自动重试。';
  } finally {
    clearTimeout(timer);
    if (request === discoveryRequest) {
      discoveryRequest = null;
      discoveryTimer = setTimeout(refreshDiscovery, 5000);
    }
  }
}

function activateTab(tabName, { focusButton = false } = {}) {
  const tabs = Array.from(document.querySelectorAll('.tab'));
  const panels = Array.from(document.querySelectorAll('.tab-panel'));
  tabs.forEach((t) => {
    const isSelected = t.dataset.tab === tabName;
    t.classList.toggle('active', isSelected);
    t.setAttribute('aria-selected', String(isSelected));
    t.setAttribute('tabindex', isSelected ? '0' : '-1');
    if (isSelected && focusButton) {
      t.focus();
    }
  });
  panels.forEach((p) => {
    const isActive = p.id === `tab-${tabName}`;
    p.classList.toggle('active', isActive);
    p.hidden = !isActive;
  });
  refreshDiscovery();
}

function renderWallpapers(items) {
  const list = $('wallpaper-list');
  list.innerHTML = '';
  items.forEach((item, idx) => {
    const li = document.createElement('li');
    li.className = 'wallpaper-item';

    const info = document.createElement('div');
    info.className = 'wallpaper-info';
    if (!item.file.startsWith('builtin://')) {
      const img = document.createElement('img');
      img.className = 'wallpaper-thumb';
      img.src = `/media/${encodeURIComponent(item.file.replace(/^media\//, ''))}`;
      img.alt = item.label || item.id;
      info.appendChild(img);
    }
    const label = document.createElement('span');
    label.className = 'wallpaper-label';
    label.textContent = (item.label || item.id) + (item.hdr_headroom > 1 ? ' · HEIC HDR' :
      item.file.endsWith('.heic.jpg') ? ' · HEIC SDR' : '');
    label.title = item.label || item.id;
    info.appendChild(label);

    const actions = document.createElement('div');
    actions.className = 'btn-row';
    if (idx > 0) {
      const up = document.createElement('button');
      up.type = 'button';
      up.className = 'btn btn-ghost btn-xs';
      up.textContent = '上移';
      up.onclick = () => reorderWallpaper(idx, idx - 1);
      actions.appendChild(up);
    }
    if (idx < items.length - 1) {
      const down = document.createElement('button');
      down.type = 'button';
      down.className = 'btn btn-ghost btn-xs';
      down.textContent = '下移';
      down.onclick = () => reorderWallpaper(idx, idx + 1);
      actions.appendChild(down);
    }
    const del = document.createElement('button');
    del.type = 'button';
    del.className = 'btn btn-danger btn-xs';
    del.textContent = '删除';
    del.onclick = async () => {
      try {
        const res = await apiJson(`/api/v1/media/wallpapers/${encodeURIComponent(item.id)}`, { method: 'DELETE' });
        applyConfigResponse(res);
        showToast('已删除壁纸');
      } catch (err) {
        showToast(`删除失败：${err.message}`);
      }
    };
    actions.appendChild(del);

    li.append(info, actions);
    list.appendChild(li);
  });
}

async function reorderWallpaper(fromIdx, toIdx) {
  try {
    const ids = currentConfig.wallpapers.items.map((w) => w.id);
    const [moved] = ids.splice(fromIdx, 1);
    ids.splice(toIdx, 0, moved);
    const res = await apiJson('/api/v1/media/wallpapers/order', {
      method: 'PUT',
      body: JSON.stringify({ ids }),
    });
    applyConfigResponse(res);
  } catch (err) {
    showToast(`排序失败：${err.message}`);
  }
}

async function compressImageForTv(file, maxW = maxWallpaperWidth, maxH = maxWallpaperHeight) {
  const bitmap = await createImageBitmap(file);
  const target = computeTargetDimensions(bitmap.width, bitmap.height, maxW, maxH);
  const canvas = document.createElement('canvas');
  canvas.width = target.width;
  canvas.height = target.height;
  const ctx = canvas.getContext('2d');
  ctx.drawImage(bitmap, 0, 0, target.width, target.height);
  bitmap.close();

  const blob = await new Promise((resolve, reject) => {
    canvas.toBlob(
      (b) => {
        if (b) {
          resolve(b);
        } else {
          canvas.toBlob((fallback) => {
            if (fallback) resolve(fallback);
            else reject(new Error('图片编码失败'));
          }, 'image/jpeg', 0.88);
        }
      },
      'image/webp',
      0.88
    );
  });
  const ext = blob.type === 'image/webp' ? 'webp' : 'jpg';
  const baseName = file.name.replace(/\.[^.]+$/, '') || 'wallpaper';
  return new File([blob], `${baseName}.${ext}`, { type: blob.type });
}

function bindEvents() {
  document.addEventListener('visibilitychange', refreshDiscovery);
  $('discovery-refresh').addEventListener('click', refreshDiscovery);
  for (const key of ['airplay_resolution', 'airplay_fps']) {
    const field = $(key);
    field.addEventListener('change', async () => {
      field.disabled = true;
      try { await patchConfig({ system: { [key]: field.value } }); }
      finally { field.value = currentConfig.system[key]; field.disabled = false; }
    });
  }
  const modes = document.querySelectorAll('#discovery-mode button');
  modes.forEach(btn => btn.addEventListener('click', async () => {
    if (currentConfig.system.discovery_mode === btn.dataset.mode) return;
    modes.forEach(b => { b.disabled = true; });
    try { await patchConfig({ system: { discovery_mode: btn.dataset.mode } }); }
    finally { modes.forEach(b => { b.disabled = false; }); }
  }));
  const tabButtons = Array.from(document.querySelectorAll('.tab'));
  tabButtons.forEach((btn, idx) => {
    btn.addEventListener('click', () => activateTab(btn.dataset.tab));
    btn.addEventListener('keydown', (ev) => {
      let nextIdx = null;
      if (ev.key === 'ArrowRight') nextIdx = (idx + 1) % tabButtons.length;
      else if (ev.key === 'ArrowLeft') nextIdx = (idx - 1 + tabButtons.length) % tabButtons.length;
      else if (ev.key === 'Home') nextIdx = 0;
      else if (ev.key === 'End') nextIdx = tabButtons.length - 1;
      if (nextIdx !== null) {
        ev.preventDefault();
        activateTab(tabButtons[nextIdx].dataset.tab, { focusButton: true });
      }
    });
  });

  $('btn-retry-save').addEventListener('click', () => {
    if (lastFailedPatch) {
      patchConfig(lastFailedPatch);
    }
  });

  $('auth-form').addEventListener('submit', async (e) => {
    e.preventDefault();
    try {
      const data = await apiJson('/api/v1/auth/login', {
        method: 'POST',
        body: JSON.stringify({ password: $('auth-password').value }),
      });
      authToken = data.token;
      localStorage.setItem(TOKEN_KEY, authToken);
      $('auth-password').value = '';
      $('auth-gate').classList.add('hidden');
      $('auth-error').classList.add('hidden');
      await loadConfigAndConnect();
    } catch {
      $('auth-error').textContent = '密码不正确，请重试';
      $('auth-error').classList.remove('hidden');
    }
  });

  $('btn-force-disconnect').addEventListener('click', async () => {
    const caster = lastSnapshot?.active_caster || '当前投屏设备';
    const confirmed = await showConfirmDialog(
      '确认强制断开投屏',
      `确定强制断开「${caster}」吗？对方的画面与声音将立即中断，电视将返回待机页。`,
      '强制断开'
    );
    if (!confirmed) return;
    try {
      const res = await apiJson('/api/v1/session/disconnect', { method: 'POST' });
      if (res.disconnected) {
        showToast('已强制断开当前投屏');
      } else {
        showToast('当前已处于待机状态');
      }
    } catch (err) {
      showToast(`断开失败：${err.message}`);
    }
  });

  // Live preview sliders (30Hz WS preview on input, cancel throttle immediately on change/commit)
  const formatSliderValue = (val, unit) => (unit === '%' ? `${val}%` : `${val} ${unit}`);
  const sliders = [
    ['slider-logo-height', 'val-logo-height', 'dp', (v) => ({ brand: { logo_height_dp: v } })],
    ['slider-title-size', 'val-title-size', 'sp', (v) => ({ brand: { title_font_size_sp: v } })],
    ['slider-room-size', 'val-room-size', 'sp', (v) => ({ room: { room_font_size_sp: v } })],
    ['slider-time-size', 'val-time-size', 'sp', (v) => ({ display: { time_font_size_sp: v } })],
    ['slider-date-size', 'val-date-size', 'sp', (v) => ({ display: { date_font_size_sp: v } })],
    ['slider-panel-width', 'val-panel-width', '%', (v) => ({ display: { panel_width_pct: v } })],
    ['slider-panel-opacity', 'val-panel-opacity', '%', (v) => ({ display: { panel_bg_opacity_pct: v } })],
    ['slider-panel-top', 'val-panel-top', 'dp', (v) => ({ display: { panel_margin_top_dp: v } })],
    ['slider-panel-bottom', 'val-panel-bottom', 'dp', (v) => ({ display: { panel_margin_bottom_dp: v } })],
    ['slider-panel-left', 'val-panel-left', 'dp', (v) => ({ display: { panel_margin_left_dp: v } })],
    ['slider-panel-right', 'val-panel-right', 'dp', (v) => ({ display: { panel_margin_right_dp: v } })],
    ['slider-qr-size', 'val-qr-size', 'dp', (v) => ({ display: { qr_size_dp: v } })],
  ];
  for (const [sliderId, labelId, unit, buildPatch] of sliders) {
    $(sliderId).addEventListener('input', () => {
      $(labelId).textContent = formatSliderValue($(sliderId).value, unit);
      sendPreviewThrottled();
    });
    $(sliderId).addEventListener('change', () => {
      sendPreviewThrottled.cancel();
      patchConfig(buildPatch(Number($(sliderId).value)));
    });
  }

  const loadingScale = $('slider-loading-scale');
  loadingScale.addEventListener('input', () => {
    $('val-loading-scale').textContent = loadingScale.value + '%';
  });
  loadingScale.addEventListener('change', () =>
    patchConfig({ display: { loading_scale_pct: Number(loadingScale.value) } })
  );

  $('btn-reset-panel-style').addEventListener('click', () => {
    const defaults = {
      panel_width_pct: STYLE_LIMITS.panelWidthPct.defaultValue,
      panel_margin_top_dp: STYLE_LIMITS.panelMarginTopDp.defaultValue,
      panel_margin_bottom_dp: STYLE_LIMITS.panelMarginBottomDp.defaultValue,
      panel_margin_left_dp: STYLE_LIMITS.panelMarginLeftDp.defaultValue,
      panel_margin_right_dp: STYLE_LIMITS.panelMarginRightDp.defaultValue,
      panel_bg_opacity_pct: STYLE_LIMITS.panelBgOpacityPct.defaultValue,
    };
    $('slider-panel-width').value = defaults.panel_width_pct;
    $('val-panel-width').textContent = `${defaults.panel_width_pct}%`;
    $('slider-panel-opacity').value = defaults.panel_bg_opacity_pct;
    $('val-panel-opacity').textContent = `${defaults.panel_bg_opacity_pct}%`;
    $('slider-panel-top').value = defaults.panel_margin_top_dp;
    $('val-panel-top').textContent = `${defaults.panel_margin_top_dp} dp`;
    $('slider-panel-bottom').value = defaults.panel_margin_bottom_dp;
    $('val-panel-bottom').textContent = `${defaults.panel_margin_bottom_dp} dp`;
    $('slider-panel-left').value = defaults.panel_margin_left_dp;
    $('val-panel-left').textContent = `${defaults.panel_margin_left_dp} dp`;
    $('slider-panel-right').value = defaults.panel_margin_right_dp;
    $('val-panel-right').textContent = `${defaults.panel_margin_right_dp} dp`;
    sendPreviewThrottled.cancel();
    patchConfig({ display: defaults });
  });

  $('toggle-logo-visible').addEventListener('change', () =>
    patchConfig({ brand: { logo_visible: $('toggle-logo-visible').checked } })
  );
  $('input-company-name').addEventListener('change', () =>
    patchConfig({ brand: { company_name: $('input-company-name').value } })
  );
  $('input-room-name').addEventListener('change', () =>
    patchConfig({ room: { room_name: $('input-room-name').value } })
  );
  $('input-custom-broadcast').addEventListener('change', () =>
    patchConfig(buildCustomBroadcastPatch($('input-custom-broadcast').value))
  );

  document.querySelectorAll('#align-segment .seg-btn').forEach((btn) => {
    btn.addEventListener('click', () => {
      if (currentConfig) currentConfig.display.info_align = btn.dataset.align;
      setSegmentActive('align-segment', 'align', btn.dataset.align);
      sendPreviewThrottled.cancel();
      patchConfig({ display: { info_align: btn.dataset.align } });
    });
  });

  $('toggle-brand-show-qr').addEventListener('change', async () => {
    const hideQr = !$('toggle-brand-show-qr').checked;
    $('toggle-hide-qr').checked = hideQr;
    const res = await patchConfig({ security: { hide_standby_qr: hideQr } });
    if (!res && currentConfig) {
      const prevHide = Boolean(currentConfig.security.hide_standby_qr);
      $('toggle-hide-qr').checked = prevHide;
      $('toggle-brand-show-qr').checked = !prevHide;
    }
  });

  document.querySelectorAll('#qr-text-segment .seg-btn').forEach((btn) => {
    btn.addEventListener('click', () => {
      const showText = btn.dataset.qrText !== 'false';
      if (currentConfig) currentConfig.display.qr_show_text = showText;
      setSegmentActive('qr-text-segment', 'qrText', String(showText));
      sendPreviewThrottled.cancel();
      sendPreviewNow();
      patchConfig({ display: { qr_show_text: showText } });
    });
  });

  $('toggle-clock-24h').addEventListener('change', () =>
    patchConfig({ display: { clock_24h: $('toggle-clock-24h').checked } })
  );
  $('toggle-show-date').addEventListener('change', () =>
    patchConfig({ display: { show_date: $('toggle-show-date').checked } })
  );
  $('toggle-wifi-hint').addEventListener('change', () =>
    patchConfig({ display: { show_wifi_hint: $('toggle-wifi-hint').checked } })
  );
  $('input-wifi-ssid').addEventListener('change', () =>
    patchConfig({ display: { wifi_ssid: $('input-wifi-ssid').value } })
  );
  $('input-wifi-pass').addEventListener('change', () =>
    patchConfig({ display: { wifi_password: $('input-wifi-pass').value } })
  );
  $('toggle-quick-code').addEventListener('change', () =>
    patchConfig({ display: { show_quick_code: $('toggle-quick-code').checked } })
  );
  $('input-welcome-notice').addEventListener('change', () =>
    patchConfig({ display: { welcome_notice: $('input-welcome-notice').value } })
  );

  // Logo upload / delete
  $('input-logo-file').addEventListener('change', async (e) => {
    const file = e.target.files?.[0];
    if (!file) return;
    try {
      setSaveStatus('saving');
      const form = new FormData();
      form.append('file', file);
      const res = await apiJson('/api/v1/media/logo', { method: 'POST', body: form });
      applyConfigResponse(res);
      setSaveStatus('saved');
      showToast('Logo 已更新');
    } catch (err) {
      setSaveStatus('error', err.message);
      showToast(`Logo 上传失败：${err.message}`);
    } finally {
      e.target.value = '';
    }
  });

  $('btn-delete-logo').addEventListener('click', async () => {
    if ($('btn-delete-logo').disabled) return;
    try {
      const res = await apiJson('/api/v1/media/logo', { method: 'DELETE' });
      applyConfigResponse(res);
      showToast('Logo 已删除');
    } catch (err) {
      showToast(`删除 Logo 失败：${err.message}`);
    }
  });

  // Layout & Theme
  document.querySelectorAll('#layout-grid .layout-card').forEach((btn) => {
    btn.addEventListener('click', () => patchConfig({ display: { layout: btn.dataset.layout } }));
  });
  document.querySelectorAll('#theme-segment .seg-btn').forEach((btn) => {
    btn.addEventListener('click', () => patchConfig({ display: { card_theme: btn.dataset.theme } }));
  });
  $('select-fit-mode').addEventListener('change', () =>
    patchConfig({ wallpapers: { fit_mode: $('select-fit-mode').value } })
  );
  $('input-interval-sec').addEventListener('change', () =>
    patchConfig({ wallpapers: { interval_sec: Number($('input-interval-sec').value) } })
  );
  $('toggle-wallpaper-motion').addEventListener('change', () =>
    patchConfig({ wallpapers: { dynamic_motion: $('toggle-wallpaper-motion').checked } })
  );
  $('toggle-wallpaper-hdr').addEventListener('change', () =>
    patchConfig({ wallpapers: { hdr_enabled: $('toggle-wallpaper-hdr').checked } })
  );
  $('toggle-wallpaper-uhd').addEventListener('change', () =>
    patchConfig({ wallpapers: { uhd_decode: $('toggle-wallpaper-uhd').checked } })
  );

  // Wallpapers per-file upload progress (preserves unsaved form state on failure)
  $('input-wallpapers').addEventListener('change', async (e) => {
    const files = Array.from(e.target.files || []);
    if (!files.length) return;
    const status = $('wallpaper-upload-status');
    const errEl = $('wallpaper-upload-error');
    errEl.classList.add('hidden');
    errEl.textContent = '';

    let succeeded = 0;
    const failures = [];
    for (let i = 0; i < files.length; i += 1) {
      const file = files[i];
      status.textContent = `正在处理第 ${i + 1}/${files.length} 张：${file.name}（压缩中）…`;
      try {
        let form, query = '';
        if (isHeic(file)) {
          const prepared = await prepareHeic(file);
          form = prepared.form;
          query = '?heicHeadroom=' + prepared.ratio;
        } else {
          const compressed = await compressImageForTv(file);
          form = new FormData();
          form.append('files', compressed, compressed.name);
        }
        const size = [...form.values()].reduce((total, f) => total + f.size, 0);
        status.textContent = `正在上传第 ${i + 1}/${files.length} 张：${file.name} (${formatBytes(size)})…`;
        const res = await apiJson('/api/v1/media/wallpapers' + query, { method: 'POST', body: form });
        applyConfigResponse(res, { preserveFocused: true });
        succeeded += 1;
      } catch (err) {
        failures.push(`${file.name}：${err.message || '上传失败'}`);
      }
    }

    if (failures.length > 0) {
      status.textContent = `壁纸上传完成：成功 ${succeeded} 张，失败 ${failures.length} 张`;
      errEl.textContent = failures.join('；');
      errEl.classList.remove('hidden');
    } else {
      status.textContent = `已完成 ${succeeded} 张壁纸上传`;
      showToast('壁纸已更新');
    }
    e.target.value = '';
  });

  // Security
  $('toggle-pin-enabled').addEventListener('change', () => {
    const enabled = $('toggle-pin-enabled').checked;
    const mode = $('select-pin-mode').value;
    updatePinControlVisibility(enabled, mode);
    patchConfig({ security: { cast_pin_enabled: enabled } });
  });
  $('select-pin-mode').addEventListener('change', () => {
    const mode = $('select-pin-mode').value;
    updatePinControlVisibility($('toggle-pin-enabled').checked, mode);
    patchConfig({ security: { cast_pin_mode: mode } });
  });
  $('input-pin-static').addEventListener('change', () => {
    const val = $('input-pin-static').value.trim();
    const errEl = $('pin-error');
    if (!isValidStaticPin(val)) {
      errEl.textContent = '固定 PIN 必须是 4 位纯数字（0000-9999），已保留原有效 PIN。';
      errEl.classList.remove('hidden');
      if (currentConfig?.security?.cast_pin_static) {
        $('input-pin-static').value = currentConfig.security.cast_pin_static;
      }
      return;
    }
    errEl.classList.add('hidden');
    patchConfig({ security: { cast_pin_static: val } });
  });
  document.querySelectorAll('#preempt-segment .seg-btn').forEach((btn) => {
    btn.addEventListener('click', () =>
      patchConfig({ security: { preemption_policy: btn.dataset.preempt } })
    );
  });
  $('toggle-diagnostics-enabled').addEventListener('change', async () => {
    const checkbox = $('toggle-diagnostics-enabled');
    checkbox.disabled = true;
    try {
      const res = await patchConfig({ security: { diagnostics_enabled: checkbox.checked } });
      checkbox.checked = Boolean((res?.config ?? currentConfig)?.security?.diagnostics_enabled);
    } finally {
      checkbox.disabled = false;
    }
  });

  $('toggle-managed-pairing').addEventListener('change', async () => {
    const enabled = $('toggle-managed-pairing').checked;
    const res = await patchConfig({ security: { managed_pairing_required: enabled } });
    if (res) {
      managedPairingRequired = Boolean(res.config?.security?.managed_pairing_required);
      if (managedPairingRequired && !activePairingSession) {
        pairingAuthorized = false;
      } else if (!managedPairingRequired) {
        pairingAuthorized = true;
      }
      renderManagedPairingUi();
    } else if (currentConfig) {
      $('toggle-managed-pairing').checked = Boolean(currentConfig.security.managed_pairing_required);
    }
  });
  $('btn-banner-pair').addEventListener('click', () => {
    activateTab('security');
    $('managed-pairing-card').scrollIntoView({ behavior: 'smooth', block: 'start' });
  });
  $('btn-request-pairing').addEventListener('click', startPairingRequest);
  $('btn-cancel-pairing').addEventListener('click', () => {
    stopPairingPolling();
    renderManagedPairingUi();
  });
  $('btn-revoke-current-pairing').addEventListener('click', async () => {
    if (!activePairingSession?.session_id) return;
    const confirmed = await showConfirmDialog(
      '确认撤销当前配对授权',
      '撤销后当前浏览器将无法修改配置或推送实时预览，需重新经电视本机确认。确定撤销吗？',
      '撤销授权'
    );
    if (!confirmed) return;
    await revokePairingSession(activePairingSession.session_id);
  });
  $('btn-refresh-pairing-sessions').addEventListener('click', refreshPairingSessions);
  $('toggle-hide-qr').addEventListener('change', async () => {
    const hideQr = $('toggle-hide-qr').checked;
    $('toggle-brand-show-qr').checked = !hideQr;
    const res = await patchConfig({ security: { hide_standby_qr: hideQr } });
    if (!res && currentConfig) {
      const prevHide = Boolean(currentConfig.security.hide_standby_qr);
      $('toggle-hide-qr').checked = prevHide;
      $('toggle-brand-show-qr').checked = !prevHide;
    }
  });
  $('btn-set-admin-pass').addEventListener('click', async () => {
    const pw = $('input-new-admin-pass').value.trim();
    if (!pw) {
      showToast('请先输入新密码');
      return;
    }
    const res = await patchConfig({ security: { new_admin_password: pw } }, { silentSuccess: true });
    if (res) {
      $('input-new-admin-pass').value = '';
      showToast('管理员密码已更新，所有会话需重新验证');
      openAuthGate('管理员密码已更新，请使用新密码重新登录。');
    }
  });
  $('btn-clear-admin-pass').addEventListener('click', async () => {
    if ($('btn-clear-admin-pass').disabled) return;
    const confirmed = await showConfirmDialog(
      '确认清除管理员密码',
      '清除密码后，同一局域网内的任意设备均可免密打开此管理页并修改配置。确定恢复免密管理吗？',
      '清除密码'
    );
    if (!confirmed) return;
    const res = await patchConfig({ security: { clear_admin_password: true } }, { silentSuccess: true });
    if (res) {
      localStorage.removeItem(TOKEN_KEY);
      authToken = '';
      showToast('已恢复免密管理');
      connectWebSocket();
    }
  });

  // System
  $('toggle-autostart').addEventListener('change', () =>
    patchConfig({ system: { auto_start_on_boot: $('toggle-autostart').checked } })
  );
  $('toggle-keep-screen').addEventListener('change', () =>
    patchConfig({ system: { keep_screen_on: $('toggle-keep-screen').checked } })
  );
  $('toggle-oled-shift').addEventListener('change', () =>
    patchConfig({ system: { oled_pixel_shift: $('toggle-oled-shift').checked } })
  );
  $('toggle-diagnostics-hud').addEventListener('change', () =>
    patchConfig({ system: { show_diagnostics_hud: $('toggle-diagnostics-hud').checked } })
  );

  // Backup Export / Import
  $('btn-export-backup').addEventListener('click', async () => {
    try {
      const res = await fetch('/api/v1/backup/export', { headers: authHeaders() });
      if (!res.ok) {
        const errText = await res.text().catch(() => '');
        showToast(`导出失败：${errText || res.status}`);
        return;
      }
      const blob = await res.blob();
      const url = URL.createObjectURL(blob);
      const a = document.createElement('a');
      a.href = url;
      a.download = `quickscreen-${Date.now()}.qsbackup.zip`;
      a.click();
      URL.revokeObjectURL(url);
      $('backup-status').textContent = '配置包已导出。';
    } catch (err) {
      showToast(`导出失败：${err.message}`);
    }
  });

  $('input-import-backup').addEventListener('change', async (e) => {
    const file = e.target.files?.[0];
    if (!file) return;
    const keepRoomName = $('toggle-keep-room-name').checked;
    const fullRestore = $('toggle-full-restore').checked;
    const impactSummary = fullRestore
      ? `即将执行全量恢复「${file.name}」：将覆盖品牌、布局、壁纸、系统参数以及管理密码与安全策略（${keepRoomName ? '保留当前房间名' : '覆盖当前房间名'}），且所有已登录会话将被立即断开。确定继续吗？`
      : `即将导入「${file.name}」：将覆盖当前电视的品牌 Logo、排版样式与壁纸图库（${keepRoomName ? '保留当前房间名' : '覆盖当前房间名'}），保留本机设备 ID 与管理密码。确定继续吗？`;
    const confirmed = await showConfirmDialog('确认导入配置包', impactSummary, '确认导入');
    if (!confirmed) {
      e.target.value = '';
      return;
    }

    const status = $('backup-status');
    status.textContent = `正在校验并导入 ${file.name} (${formatBytes(file.size)})…`;
    try {
      const form = new FormData();
      form.append('file', file);
      const url = buildBackupImportUrl(keepRoomName, fullRestore);
      const res = await apiJson(url, { method: 'POST', body: form });
      applyConfigResponse(res);
      status.textContent = fullRestore ? '全量配置已恢复。' : '品牌与布局配置已克隆完成。';
      showToast('配置包导入成功');
    } catch (err) {
      status.textContent = `导入失败（原配置未改动）：${err.message}`;
      showToast(`导入失败：${err.message}`);
    } finally {
      e.target.value = '';
    }
  });

  // Update Check & Local APK Upload
  $('btn-check-update').addEventListener('click', async () => {
    const resultEl = $('update-check-result');
    resultEl.textContent = '正在检查更新…';
    try {
      const info = await apiJson('/api/v1/update/check');
      resultEl.textContent = info.offline
        ? '暂时无法获取或验证更新，可使用下方本地上传 APK 升级。'
        : info.update_available
          ? `发现新版本 v${info.latest_version}（当前 v${info.current_version}），可在电视设置中下载并安装。`
          : `已是最新版本 v${info.current_version}`;
    } catch (err) {
      resultEl.textContent = `检查更新失败：${err.message}`;
    }
  });

  $('input-apk-file').addEventListener('change', (e) => {
    const file = e.target.files?.[0];
    if (!file) return;
    const progress = $('apk-progress');
    const status = $('apk-status');
    progress.classList.remove('hidden');
    progress.value = 0;
    status.textContent = `阶段 1/3：正在上传 ${file.name} (${formatBytes(file.size)})…`;

    const xhr = new XMLHttpRequest();
    xhr.open('POST', '/api/v1/system/apk');
    if (authToken) xhr.setRequestHeader('Authorization', `Bearer ${authToken}`);
    if (pairingToken) xhr.setRequestHeader('X-QuickScreen-Pairing-Token', pairingToken);
    xhr.upload.onprogress = (ev) => {
      if (ev.lengthComputable) {
        const pct = Math.round((ev.loaded / ev.total) * 100);
        progress.value = pct;
        status.textContent = pct < 100
          ? `阶段 1/3：正在上传 ${file.name} (${pct}%)…`
          : '阶段 2/3：已收到文件，正在校验包名、版本与签名证书…';
      }
    };
    xhr.onload = () => {
      let parsed = {};
      try {
        parsed = JSON.parse(xhr.responseText || '{}');
      } catch {
        parsed = { error: xhr.responseText || `HTTP ${xhr.status}` };
      }
      const feedback = formatApkUploadFeedback(xhr.status, parsed);
      status.textContent = feedback.message;
      if (feedback.ok) {
        showToast('校验通过，请在电视端确认安装');
      } else if (xhr.status === 403 && feedback.errorCode === 'PAIRING_REQUIRED') {
        managedPairingRequired = true;
        pairingAuthorized = false;
        setPairingToken('', null);
        renderManagedPairingUi();
        showToast('受管模式下需先完成电视配对授权');
      }
      e.target.value = '';
    };
    xhr.onerror = () => {
      status.textContent = '上传中断，请检查手机与电视是否在同局域网并重试。';
      e.target.value = '';
    };
    const form = new FormData();
    form.append('file', file);
    xhr.send(form);
  });
}

async function loadConfigAndConnect() {
  const data = await apiJson('/api/v1/config');
  applyConfigResponse(data, { preserveFocused: false });
  renderManagedPairingUi();
  if (managedPairingRequired && pairingAuthorized) {
    await refreshPairingSessions();
  }
  connectWebSocket();
}

async function init() {
  bindEvents();
  try {
    const bootstrap = await fetch('/api/v1/bootstrap', { headers: authHeaders() }).then((r) => r.json());
    $('top-room-name').textContent = bootstrap.room_name || 'QuickScreen TV';
    $('app-version').textContent = `v${bootstrap.app_version || '1.0.0'}`;
    if (bootstrap.max_wallpaper_width && bootstrap.max_wallpaper_height) {
      maxWallpaperWidth = bootstrap.max_wallpaper_width;
      maxWallpaperHeight = bootstrap.max_wallpaper_height;
    }
    if (bootstrap.recovery_warning) {
      const banner = $('recovery-banner');
      banner.textContent = bootstrap.recovery_warning;
      banner.classList.remove('hidden');
    }
    updateCastSnapshot(bootstrap);
    applyPairingStateFromPayload(bootstrap);

    if (bootstrap.auth_required && !authToken) {
      $('auth-gate').classList.remove('hidden');
      return;
    }
    await loadConfigAndConnect();
  } catch {
    // 401 handler opens auth gate or offline notice shown
  }
}

init();
