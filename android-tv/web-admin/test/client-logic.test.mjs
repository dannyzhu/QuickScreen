import test from 'node:test';
import assert from 'node:assert/strict';
import {
  STYLE_LIMITS,
  buildAuthHeaders,
  buildWsAuthMessage,
  computeTargetDimensions,
  buildPreviewBrandStylePayload,
  createTrailingThrottle,
  buildBackupImportUrl,
  buildCustomBroadcastPatch,
  formatApkUploadFeedback,
  formatCastStatusLabel,
  formatPairingRemaining,
  formatVerificationCode,
  isValidStaticPin,
  shouldRefreshConfigForSnapshot,
  formatBytes,
} from '../src/client-logic.mjs';

test('computeTargetDimensions scales oversized 4K+ photos down within 3840x2160 preserving aspect ratio', () => {
  const res = computeTargetDimensions(6000, 4000, 3840, 2160);
  assert.equal(res.width, 3240);
  assert.equal(res.height, 2160);
});

test('computeTargetDimensions scales wide panoramas within 1920x1080 for 1080p boxes', () => {
  const res = computeTargetDimensions(4032, 2268, 1920, 1080);
  assert.equal(res.width, 1920);
  assert.equal(res.height, 1080);
});

test('computeTargetDimensions never upscales small images', () => {
  const res = computeTargetDimensions(1280, 720, 3840, 2160);
  assert.equal(res.width, 1280);
  assert.equal(res.height, 720);
});

test('buildPreviewBrandStylePayload clamps all slider bounds and validates info_align', () => {
  const msg = buildPreviewBrandStylePayload({
    logoHeightDp: 500,
    titleFontSizeSp: 8,
    timeFontSizeSp: 120,
    dateFontSizeSp: 4,
    roomFontSizeSp: 99,
    infoAlign: 'center',
    panelWidthPct: 90,
    panelMarginTopDp: -12,
    panelMarginBottomDp: 200,
    panelMarginLeftDp: -1,
    panelMarginRightDp: 150,
    panelBgOpacityPct: 140,
    qrSizeDp: 300,
    qrShowText: false,
  });
  assert.deepEqual(msg, {
    type: 'PREVIEW_BRAND_STYLE',
    logo_height_dp: 160,
    title_font_size_sp: 18,
    time_font_size_sp: 96,
    date_font_size_sp: 12,
    room_font_size_sp: 48,
    info_align: 'center',
    panel_width_pct: 58,
    panel_margin_top_dp: 0,
    panel_margin_bottom_dp: 96,
    panel_margin_left_dp: 0,
    panel_margin_right_dp: 96,
    panel_bg_opacity_pct: 100,
    qr_size_dp: 180,
    qr_show_text: false,
  });

  const fallbackAlign = buildPreviewBrandStylePayload({
    logoHeightDp: 56,
    titleFontSizeSp: 32,
    timeFontSizeSp: 54,
    dateFontSizeSp: 16,
    roomFontSizeSp: 22,
    infoAlign: 'right',
    panelWidthPct: 10,
    panelBgOpacityPct: -5,
    qrSizeDp: 12,
  });
  assert.equal(fallbackAlign.info_align, 'left');
  assert.equal(fallbackAlign.panel_width_pct, STYLE_LIMITS.panelWidthPct.min);
  assert.equal(fallbackAlign.panel_bg_opacity_pct, STYLE_LIMITS.panelBgOpacityPct.min);
  assert.equal(fallbackAlign.panel_margin_top_dp, STYLE_LIMITS.panelMarginTopDp.defaultValue);
  assert.equal(fallbackAlign.panel_margin_bottom_dp, STYLE_LIMITS.panelMarginBottomDp.defaultValue);
  assert.equal(fallbackAlign.panel_margin_left_dp, STYLE_LIMITS.panelMarginLeftDp.defaultValue);
  assert.equal(fallbackAlign.panel_margin_right_dp, STYLE_LIMITS.panelMarginRightDp.defaultValue);
  assert.equal(fallbackAlign.qr_size_dp, STYLE_LIMITS.qrSizeDp.min);
  assert.equal(fallbackAlign.qr_show_text, true);
});

test('buildPreviewBrandStylePayload handles qr_size_dp bounds and qr_show_text defaults', () => {
  assert.deepEqual(STYLE_LIMITS.qrSizeDp, { min: 24, max: 180, defaultValue: 30 });

  const defaults = buildPreviewBrandStylePayload({});
  assert.equal(defaults.qr_size_dp, 30);
  assert.equal(defaults.qr_show_text, true);

  const qrOnly = buildPreviewBrandStylePayload({ qrSizeDp: 120, qrShowText: false });
  assert.equal(qrOnly.qr_size_dp, 120);
  assert.equal(qrOnly.qr_show_text, false);

  const minAllowed = buildPreviewBrandStylePayload({ qrSizeDp: 24, qrShowText: false });
  assert.equal(minAllowed.qr_size_dp, 24);
  assert.equal(minAllowed.qr_show_text, false);

  const clampedLow = buildPreviewBrandStylePayload({ qrSizeDp: 10, qrShowText: true });
  assert.equal(clampedLow.qr_size_dp, 24);
  assert.equal(clampedLow.qr_show_text, true);

  const clampedHigh = buildPreviewBrandStylePayload({ qrSizeDp: 999, qrShowText: 'false' });
  assert.equal(clampedHigh.qr_size_dp, 180);
  assert.equal(clampedHigh.qr_show_text, false);
});

test('createTrailingThrottle limits calls to interval and delivers final trailing value', async () => {
  const sent = [];
  let now = 1000;
  let scheduled = null;
  const throttled = createTrailingThrottle(
    33,
    (v) => sent.push(v),
    () => now,
    (fn, delay) => {
      scheduled = { fn, delay };
      return 1;
    },
    () => {
      scheduled = null;
    }
  );

  throttled(1);
  now = 1010;
  throttled(2);
  now = 1020;
  throttled(3);

  assert.deepEqual(sent, [1]);
  assert.ok(scheduled !== null);
  now = 1033;
  scheduled.fn();
  assert.deepEqual(sent, [1, 3]);
});

test('buildBackupImportUrl encodes keep_room_name and full_restore flags and formatBytes formats human sizes', () => {
  assert.equal(buildBackupImportUrl(true), '/api/v1/backup/import?keep_room_name=true');
  assert.equal(buildBackupImportUrl(false), '/api/v1/backup/import?keep_room_name=false');
  assert.equal(buildBackupImportUrl(true, true), '/api/v1/backup/import?keep_room_name=true&full_restore=true');
  assert.equal(formatBytes(512), '512 B');
  assert.equal(formatBytes(1536), '1.5 KB');
  assert.equal(formatBytes(2 * 1024 * 1024), '2.0 MB');
});

test('buildCustomBroadcastPatch sends clear_custom_broadcast_name when emptied and trims non-empty names', () => {
  assert.deepEqual(buildCustomBroadcastPatch(''), {
    room: { custom_broadcast_name: null, clear_custom_broadcast_name: true },
  });
  assert.deepEqual(buildCustomBroadcastPatch('   '), {
    room: { custom_broadcast_name: null, clear_custom_broadcast_name: true },
  });
  assert.deepEqual(buildCustomBroadcastPatch('  展厅电视  '), {
    room: { custom_broadcast_name: '展厅电视' },
  });
});

test('isValidStaticPin accepts only 4 ASCII digits', () => {
  assert.equal(isValidStaticPin('0042'), true);
  assert.equal(isValidStaticPin('4829'), true);
  assert.equal(isValidStaticPin('12'), false);
  assert.equal(isValidStaticPin('12a4'), false);
  assert.equal(isValidStaticPin('12345'), false);
  assert.equal(isValidStaticPin(''), false);
});

test('createTrailingThrottle.cancel stops pending trailing call and preview payload attaches config_version and client_id', () => {
  const sent = [];
  let now = 1000;
  let scheduled = null;
  const throttled = createTrailingThrottle(
    33,
    (v) => sent.push(v),
    () => now,
    (fn, delay) => {
      scheduled = { fn, delay };
      return 1;
    },
    () => {
      scheduled = null;
    }
  );

  throttled('first');
  now = 1010;
  throttled('stale-trailing');
  assert.ok(scheduled !== null);
  throttled.cancel();
  assert.equal(scheduled, null);
  assert.deepEqual(sent, ['first']);

  const payload = buildPreviewBrandStylePayload({
    logoHeightDp: 80,
    configVersion: 7,
    clientId: 'tab-abc',
  });
  assert.equal(payload.config_version, 7);
  assert.equal(payload.client_id, 'tab-abc');
});

test('shouldRefreshConfigForSnapshot detects newer config_version for multi-tab live sync', () => {
  assert.equal(shouldRefreshConfigForSnapshot(1, 2), true);
  assert.equal(shouldRefreshConfigForSnapshot(2, 2), false);
  assert.equal(shouldRefreshConfigForSnapshot(3, 2), false);
  assert.equal(shouldRefreshConfigForSnapshot(null, 1), true);
});

test('buildAuthHeaders and buildWsAuthMessage attach bearer token and managed pairing token cleanly', () => {
  assert.deepEqual(
    buildAuthHeaders({ authToken: 'adm-1', pairingToken: 'pair-2', extra: { Accept: 'application/json' } }),
    {
      Accept: 'application/json',
      Authorization: 'Bearer adm-1',
      'X-QuickScreen-Pairing-Token': 'pair-2',
    }
  );
  assert.deepEqual(buildAuthHeaders({ authToken: '', pairingToken: '' }), {});

  assert.deepEqual(buildWsAuthMessage({ authToken: 'adm-1', pairingToken: 'pair-2' }), {
    type: 'AUTH',
    token: 'adm-1',
    pairing_token: 'pair-2',
  });
  assert.deepEqual(buildWsAuthMessage({ pairingToken: 'pair-only' }), {
    type: 'AUTH',
    pairing_token: 'pair-only',
  });
  assert.equal(buildWsAuthMessage({ authToken: '', pairingToken: '' }), null);
});

test('formatVerificationCode and formatPairingRemaining format 6-digit codes and expiry text', () => {
  assert.equal(formatVerificationCode('482910'), '482 910');
  assert.equal(formatVerificationCode(''), '------');
  assert.equal(formatPairingRemaining(1000, 2000), '已过期');
  assert.equal(formatPairingRemaining(46_000, 1_000), '剩余 45 秒');
  assert.equal(formatPairingRemaining(125_000, 5_000), '剩余 2 分钟');
  assert.equal(formatPairingRemaining(130_000, 5_000), '剩余 2 分 5 秒');
});

test('formatApkUploadFeedback maps structured precheck stages and error codes', () => {
  const ok = formatApkUploadFeedback(200, { accepted: true, stage: 'awaiting_tv_confirm', version_code: 101 });
  assert.equal(ok.ok, true);
  assert.equal(ok.stage, 'awaiting_tv_confirm');
  assert.match(ok.message, /101/);

  const downgrade = formatApkUploadFeedback(400, {
    accepted: false,
    stage: 'precheck_failed',
    error_code: 'VERSION_DOWNGRADE',
    error: '99 < 100',
  });
  assert.equal(downgrade.ok, false);
  assert.equal(downgrade.errorCode, 'VERSION_DOWNGRADE');
  assert.match(downgrade.message, /禁止降级/);

  const sig = formatApkUploadFeedback(400, {
    accepted: false,
    stage: 'precheck_failed',
    error_code: 'SIGNATURE_MISMATCH',
    error: 'cert mismatch',
  });
  assert.match(sig.message, /签名证书/);
});

test('formatCastStatusLabel distinguishes grace countdown waiting first frame and background state', () => {
  assert.equal(
    formatCastStatusLabel({ cast_state: 'RECONNECT_GRACE', active_caster: 'Alice', grace_remaining_sec: 11 }),
    'Alice · 断线保活 11s'
  );
  assert.equal(
    formatCastStatusLabel({ cast_state: 'CASTING_QSD', active_caster: 'Bob', has_first_frame: false }),
    'Bob · 等待首帧'
  );
  assert.equal(
    formatCastStatusLabel({
      cast_state: 'CASTING_QSD',
      active_caster: 'Carol',
      active_mode: 'mirror',
      has_first_frame: true,
      app_in_foreground: false,
    }),
    'Carol · mirror（电视后台）'
  );
});

test('discovery distinguishes outgoing records, external reception and deferred changes', async () => {
  const { discoveryView } = await import('../src/client-logic.mjs');
  const info = { backend: 'local', applied: 'auto', addresses: 'ipv4', local: 'ok',
    last_send_seconds: 2, reception: 'unknown', repairs: 0, registered: ['DIRECT'] };
  assert.match(discoveryView({ ...info, busy: true }, 'auto').local, /暂停/);
  assert.match(discoveryView({ ...info, applied: 'ipv4_only', reception: 'silent' }, 'ipv4_only').hint, /路由器/);
  assert.match(discoveryView(info, 'auto').reception, /尚未/);
  assert.match(discoveryView({ ...info, busy: true }, 'ipv4_only').hint, /空闲/);
  const degraded = discoveryView({ ...info, fallback: true, reception: 'silent', last_peer_seconds: 63 }, 'auto');
  assert.match(degraded.address, /IPv4/);
  assert.match(degraded.reception, /63/);
  assert.equal(degraded.warning, true);
  assert.match(discoveryView({ ...info, backend: 'system' }, 'ipv4_only').hint, /系统/);
});
