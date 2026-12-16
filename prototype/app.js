(() => {
  'use strict';

  // ==================== BESPOKE BUILT-IN SVG LOGOS & WALLPAPERS ====================
  const BUILTIN_LOGOS = {
    geometric: `<svg viewBox="0 0 180 56" fill="none" xmlns="http://www.w3.org/2000/svg">
      <rect x="2" y="6" width="44" height="44" rx="11" fill="#38bdf8" fill-opacity="0.18" stroke="#38bdf8" stroke-width="2.5"/>
      <path d="M15 34L24 18L33 34H15Z" stroke="#38bdf8" stroke-width="2.6" stroke-linejoin="round"/>
      <circle cx="24" cy="29" r="3" fill="#f8fafc"/>
      <text x="58" y="34" fill="currentColor" font-family="system-ui, sans-serif" font-size="22" font-weight="700" letter-spacing="-0.5">WUJIE</text>
    </svg>`,
    hexagon: `<svg viewBox="0 0 56 56" fill="none" xmlns="http://www.w3.org/2000/svg">
      <polygon points="28,4 50,16 50,40 28,52 6,40 6,16" fill="#0284c7" fill-opacity="0.22" stroke="#38bdf8" stroke-width="2.8"/>
      <polygon points="28,15 39,21.5 39,34.5 28,41 17,34.5 17,21.5" fill="#38bdf8"/>
    </svg>`,
    minimal: `<svg viewBox="0 0 132 48" fill="none" xmlns="http://www.w3.org/2000/svg">
      <rect x="2" y="4" width="40" height="40" rx="8" fill="#f8fafc"/>
      <rect x="11" y="13" width="22" height="14" rx="3" stroke="#0f172a" stroke-width="2.6"/>
      <path d="M17 33h10" stroke="#0284c7" stroke-width="2.8" stroke-linecap="round"/>
      <text x="54" y="31" fill="currentColor" font-family="system-ui, sans-serif" font-size="20" font-weight="700">CORP</text>
    </svg>`
  };

  function makeSvgDataUrl(svgString) {
    return `url("data:image/svg+xml;utf8,${encodeURIComponent(svgString)}")`;
  }

  const BUILTIN_WALLPAPERS = [
    {
      id: 'wp-aurora',
      label: '极光建筑网格',
      bg: makeSvgDataUrl(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1280 720">
        <defs>
          <linearGradient id="g1" x1="0" y1="0" x2="1" y2="1">
            <stop offset="0%" stop-color="#071324"/>
            <stop offset="52%" stop-color="#0f2942"/>
            <stop offset="100%" stop-color="#082f49"/>
          </linearGradient>
          <radialGradient id="g2" cx="28%" cy="32%" r="55%">
            <stop offset="0%" stop-color="#38bdf8" stop-opacity="0.52"/>
            <stop offset="100%" stop-color="#38bdf8" stop-opacity="0"/>
          </radialGradient>
          <radialGradient id="g3" cx="76%" cy="74%" r="48%">
            <stop offset="0%" stop-color="#2dd4bf" stop-opacity="0.34"/>
            <stop offset="100%" stop-color="#2dd4bf" stop-opacity="0"/>
          </radialGradient>
        </defs>
        <rect width="1280" height="720" fill="url(#g1)"/>
        <rect width="1280" height="720" fill="url(#g2)"/>
        <rect width="1280" height="720" fill="url(#g3)"/>
        <g stroke="#7dd3fc" stroke-opacity="0.14" stroke-width="1">
          <path d="M0 180H1280M0 360H1280M0 540H1280M320 0V720M640 0V720M960 0V720"/>
        </g>
        <path d="M-40 560 C 260 410, 480 650, 820 430 C 1020 300, 1180 390, 1320 270 L 1320 760 L -40 760 Z" fill="#0ea5e9" fill-opacity="0.16"/>
        <path d="M-40 620 C 310 510, 560 700, 910 500 C 1100 390, 1210 470, 1320 390 L 1320 760 L -40 760 Z" fill="#38bdf8" fill-opacity="0.12"/>
      </svg>`)
    },
    {
      id: 'wp-studio',
      label: '现代会议室晨光',
      bg: makeSvgDataUrl(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1280 720">
        <defs>
          <linearGradient id="s1" x1="0" y1="0" x2="1" y2="1">
            <stop offset="0%" stop-color="#111827"/>
            <stop offset="55%" stop-color="#1f2937"/>
            <stop offset="100%" stop-color="#1e3a5f"/>
          </linearGradient>
          <radialGradient id="s2" cx="20%" cy="20%" r="60%">
            <stop offset="0%" stop-color="#f59e0b" stop-opacity="0.32"/>
            <stop offset="100%" stop-color="#f59e0b" stop-opacity="0"/>
          </radialGradient>
        </defs>
        <rect width="1280" height="720" fill="url(#s1)"/>
        <rect width="1280" height="720" fill="url(#s2)"/>
        <circle cx="960" cy="210" r="240" fill="#38bdf8" fill-opacity="0.14"/>
        <rect x="110" y="130" width="460" height="460" rx="28" fill="#ffffff" fill-opacity="0.04" stroke="#ffffff" stroke-opacity="0.1"/>
        <rect x="160" y="190" width="360" height="220" rx="14" fill="#38bdf8" fill-opacity="0.12"/>
        <rect x="160" y="440" width="210" height="24" rx="12" fill="#f8fafc" fill-opacity="0.22"/>
        <rect x="160" y="484" width="300" height="16" rx="8" fill="#f8fafc" fill-opacity="0.12"/>
      </svg>`)
    },
    {
      id: 'wp-coastal',
      label: '深海山峦暮色',
      bg: makeSvgDataUrl(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1280 720">
        <defs>
          <linearGradient id="c1" x1="0" y1="0" x2="0" y2="1">
            <stop offset="0%" stop-color="#0a1628"/>
            <stop offset="55%" stop-color="#133a5c"/>
            <stop offset="100%" stop-color="#0b2239"/>
          </linearGradient>
        </defs>
        <rect width="1280" height="720" fill="url(#c1)"/>
        <circle cx="340" cy="210" r="95" fill="#bae6fd" fill-opacity="0.24"/>
        <path d="M0 470 L240 310 L510 450 L790 270 L1080 430 L1280 340 L1280 720 L0 720 Z" fill="#0f2c47"/>
        <path d="M0 550 L310 420 L610 530 L940 385 L1280 510 L1280 720 L0 720 Z" fill="#091d31"/>
      </svg>`)
    }
  ];

  // Crisp deterministic inline SVG QR Matrix (offline zero-dependency)
  function buildQrSvg() {
    const size = 21;
    let cells = '';
    const isFinder = (r, c) =>
      (r < 7 && c < 7) || (r < 7 && c >= size - 7) || (r >= size - 7 && c < 7);

    for (let r = 0; r < size; r++) {
      for (let c = 0; c < size; c++) {
        let on = false;
        if (isFinder(r, c)) {
          const lr = r >= size - 7 ? r - (size - 7) : r;
          const lc = c >= size - 7 ? c - (size - 7) : c;
          on =
            lr === 0 || lr === 6 || lc === 0 || lc === 6 ||
            (lr >= 2 && lr <= 4 && lc >= 2 && lc <= 4);
        } else {
          on = ((r * 17 + c * 31 + (r ^ c) * 7) % 5) < 2;
        }
        if (on) {
          cells += `<rect x="${c}" y="${r}" width="1" height="1" fill="#0f172a"/>`;
        }
      }
    }
    return `<svg viewBox="0 0 ${size} ${size}" width="56" height="56" xmlns="http://www.w3.org/2000/svg">${cells}</svg>`;
  }

  // ==================== SHARED APPLICATION STATE ====================
  const state = {
    brand: {
      logoVisible: true,
      logoPreset: 'geometric',
      logoCustomUrl: null,
      logoHeightDp: 56,
      companyName: 'Wujie Studio',
      titleFontSizeSp: 32
    },
    roomName: '302 观澜会议室',
    roomFontSizeSp: 22,
    timeFontSizeSp: 54,
    dateFontSizeSp: 16,
    welcomeNotice: '支持 iPhone 屏幕镜像或使用 QuickScreen 桌面端无线扩展副屏',
    layout: 'split', // split | immersive | guide
    theme: 'dark',   // dark | light
    infoAlign: 'left', // left | center
    clock24h: true,
    showDate: true,
    showWifi: true,
    wifiSsid: 'Office-5G',
    wifiPass: '',
    showQuickCode: true,
    quickCode: '000-5CC',
    lanIp: '192.168.1.88',
    controlPort: 9870,
    posterFit: 'cover',
    wallpapers: BUILTIN_WALLPAPERS.slice(),
    activeWallpaperIdx: 0,
    intervalSec: 15,
    security: {
      castPinEnabled: false,
      castPin: '4829',
      preemptPolicy: 'last_wins', // last_wins | first_locked
      hideQr: false,
      adminLockEnabled: false
    },
    system: {
      bootStart: true,
      oledShift: false
    },
    cast: {
      engine: 'IDLE', // IDLE | QSD | AP_MIRROR | AP_VIDEO | AP_AUDIO
      casterName: '',
      mode: 'extend', // mirror | extend | app_window
      resolution: '4k_hidpi',
      appWindow: 'keynote',
      audioToTv: true,
      dualAudio: false,
      graceActive: false,
      graceSeconds: 15
    },
    macSelectedDeviceId: 'tv-live',
    pendingConnectTrigger: null
  };

  let toastTimer = null;
  let graceInterval = null;
  let slideshowTimer = null;

  const APP_WINDOWS = {
    keynote: { app: 'Keynote', title: 'Q4 产品发布会.key', res: '1600×1000' },
    chrome: { app: 'Google Chrome', title: 'QuickScreen 产品演示', res: '1440×900' },
    vscode: { app: 'Visual Studio Code', title: 'quickscreen', res: '1512×982' }
  };

  function getSelectedAppWindow() {
    return APP_WINDOWS[state.cast.appWindow] || APP_WINDOWS.keynote;
  }

  function getCastModeDisplayName(mode = state.cast.mode) {
    if (mode === 'extend') return '扩展副屏';
    if (mode === 'app_window') return '应用窗口共享';
    return '镜像屏幕';
  }

  // ==================== HELPER: SYNC RANGE SLIDER PROGRESS ====================
  function syncSlider(slider) {
    slider.style.setProperty('--attr-min', slider.min || '0');
    slider.style.setProperty('--attr-max', slider.max || '100');
    slider.style.setProperty('--control-value', slider.value);
  }

  // ==================== RENDERING ENGINE ====================
  const el = {
    tvScreen: document.getElementById('tv-screen'),
    tvBgLayer: document.getElementById('tv-bg-layer'),
    tvPosterFrame: document.getElementById('tv-poster-frame'),
    tvPosterMedia: document.getElementById('tv-poster-media'),
    tvSlideshowDots: document.getElementById('tv-slideshow-dots'),
    tvGuideCard: document.getElementById('tv-guide-card'),
    tvRightPane: document.getElementById('tv-right-pane'),
    tvLogoWrap: document.getElementById('tv-logo-wrap'),
    tvLogoImg: document.getElementById('tv-logo-img'),
    tvLogoSvgHost: document.getElementById('tv-logo-svg-host'),
    tvCompanyName: document.getElementById('tv-company-name'),
    tvTime: document.getElementById('tv-time'),
    tvDate: document.getElementById('tv-date'),
    tvWifiLine: document.getElementById('tv-wifi-line'),
    tvWifiText: document.getElementById('tv-wifi-text'),
    tvCodeLine: document.getElementById('tv-code-line'),
    tvCodeText: document.getElementById('tv-code-text'),
    tvPinLine: document.getElementById('tv-pin-line'),
    tvPinText: document.getElementById('tv-pin-text'),
    tvWelcomeNotice: document.getElementById('tv-welcome-notice'),
    tvQrCard: document.getElementById('tv-qr-card'),
    tvQrMatrix: document.getElementById('tv-qr-matrix'),
    tvStandbyLayer: document.getElementById('tv-standby-layer'),
    tvCastLayer: document.getElementById('tv-cast-layer'),
    tvCastSurface: document.getElementById('tv-cast-surface'),
    tvReconnectOverlay: document.getElementById('tv-reconnect-overlay'),
    tvGraceCountdown: document.getElementById('tv-grace-countdown'),
    tvToast: document.getElementById('tv-toast'),
    tvLiveMetrics: document.getElementById('tv-live-metrics'),
    headerRoomSync: document.getElementById('header-room-sync'),
    phoneCastSummary: document.getElementById('phone-cast-summary'),
    phoneForceDisconnect: document.getElementById('phone-force-disconnect'),
    wallpaperGrid: document.getElementById('wallpaper-grid')
  };

  function showTvToast(message) {
    el.tvToast.textContent = message;
    el.tvToast.hidden = false;
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => {
      el.tvToast.hidden = true;
    }, 2500);
  }

  function updateClocks() {
    const now = new Date();
    let hours = now.getHours();
    const minutes = String(now.getMinutes()).padStart(2, '0');
    let suffix = '';
    if (!state.clock24h) {
      suffix = hours >= 12 ? ' PM' : ' AM';
      hours = hours % 12 || 12;
    }
    const timeText = `${String(hours).padStart(2, '0')}:${minutes}${suffix}`;
    el.tvTime.textContent = timeText;
    const macClock = document.getElementById('mac-menubar-clock');
    if (macClock) macClock.textContent = timeText;

    const weekdays = ['星期日', '星期一', '星期二', '星期三', '星期四', '星期五', '星期六'];
    el.tvDate.textContent = `${now.getFullYear()}年${now.getMonth() + 1}月${now.getDate()}日 · ${weekdays[now.getDay()]}`;
    el.tvDate.hidden = !state.showDate;
  }

  function renderWallpaperGallery() {
    el.wallpaperGrid.innerHTML = '';
    state.wallpapers.forEach((wp, idx) => {
      const btn = document.createElement('button');
      btn.type = 'button';
      btn.className = `wp-thumb${idx === state.activeWallpaperIdx ? ' is-active' : ''}`;
      btn.style.backgroundImage = wp.bg;
      btn.setAttribute('aria-label', `选择壁纸 ${wp.label}`);
      btn.innerHTML = `<span class="wp-thumb-label">${wp.label}</span>`;
      btn.addEventListener('click', () => {
        state.activeWallpaperIdx = idx;
        renderAll();
      });
      el.wallpaperGrid.appendChild(btn);
    });
  }

  function renderTv() {
    // Layout, alignment & theme classes
    el.tvScreen.classList.remove('layout-split', 'layout-immersive', 'layout-guide', 'theme-dark', 'theme-light');
    el.tvScreen.classList.add(`layout-${state.layout}`, `theme-${state.theme}`);
    el.tvScreen.classList.toggle('oled-shifted', state.system.oledShift);
    el.tvRightPane.classList.toggle('align-center', state.infoAlign === 'center');

    // Sync info alignment radios
    document.querySelectorAll('input[name="info-align"]').forEach((radio) => {
      radio.checked = radio.value === state.infoAlign;
    });

    // Quick layout switcher buttons
    document.querySelectorAll('[data-layout-quick]').forEach((btn) => {
      btn.classList.toggle('is-active', btn.dataset.layoutQuick === state.layout);
    });
    document.querySelectorAll('input[name="tv-layout"]').forEach((radio) => {
      radio.checked = radio.value === state.layout;
    });

    // Guide vs Poster pane
    el.tvPosterFrame.hidden = state.layout === 'guide';
    el.tvGuideCard.hidden = state.layout !== 'guide';

    // Active Wallpaper
    const activeWp = state.wallpapers[state.activeWallpaperIdx] || state.wallpapers[0];
    el.tvBgLayer.style.backgroundImage = activeWp.bg;
    el.tvPosterMedia.style.backgroundImage = activeWp.bg;
    el.tvPosterMedia.classList.toggle('fit-cover', state.posterFit === 'cover');
    el.tvPosterMedia.classList.toggle('fit-contain', state.posterFit === 'contain');

    // Slideshow dots
    el.tvSlideshowDots.innerHTML = '';
    if (state.wallpapers.length > 1) {
      state.wallpapers.forEach((_, i) => {
        const dot = document.createElement('span');
        dot.className = `tv-slideshow-dot${i === state.activeWallpaperIdx ? ' is-active' : ''}`;
        el.tvSlideshowDots.appendChild(dot);
      });
    }

    // Logo above Company Name + Dynamic Logo Size
    el.tvLogoWrap.hidden = !state.brand.logoVisible;
    el.tvScreen.style.setProperty('--tv-logo-height', `${state.brand.logoHeightDp}px`);
    if (state.brand.logoCustomUrl) {
      el.tvLogoImg.src = state.brand.logoCustomUrl;
      el.tvLogoImg.hidden = false;
      el.tvLogoSvgHost.hidden = true;
    } else {
      el.tvLogoImg.hidden = true;
      el.tvLogoSvgHost.hidden = false;
      el.tvLogoSvgHost.innerHTML = BUILTIN_LOGOS[state.brand.logoPreset] || BUILTIN_LOGOS.geometric;
    }

    // Company Name, Time, Date, Room Name + Dynamic Font Sizes
    const nameTrimmed = state.brand.companyName.trim();
    el.tvCompanyName.hidden = !nameTrimmed;
    el.tvCompanyName.textContent = nameTrimmed;
    el.tvScreen.style.setProperty('--tv-title-size', `${state.brand.titleFontSizeSp}px`);
    el.tvScreen.style.setProperty('--tv-time-size', `${state.timeFontSizeSp}px`);
    el.tvScreen.style.setProperty('--tv-date-size', `${state.dateFontSizeSp}px`);
    el.tvScreen.style.setProperty('--tv-room-size', `${state.roomFontSizeSp}px`);

    // Room Name sync across entire app
    document.querySelectorAll('.js-room-name').forEach((node) => {
      node.textContent = state.roomName || '未命名房间';
    });
    document.querySelectorAll('.js-quick-code').forEach((node) => {
      node.textContent = state.quickCode;
    });

    // Optional lines
    el.tvWifiLine.hidden = !state.showWifi;
    el.tvWifiText.textContent = state.wifiPass
      ? `${state.wifiSsid} · 密码 ${state.wifiPass}`
      : state.wifiSsid;

    el.tvCodeLine.hidden = !state.showQuickCode;
    el.tvCodeText.textContent = `${state.quickCode} · ${state.lanIp}:${state.controlPort}`;

    el.tvPinLine.hidden = !state.security.castPinEnabled;
    el.tvPinText.textContent = state.security.castPin;

    const notice = state.welcomeNotice.trim();
    el.tvWelcomeNotice.hidden = !notice;
    el.tvWelcomeNotice.textContent = notice;

    // QR Code visibility
    el.tvQrCard.hidden = state.security.hideQr;

    // Casting vs Standby state on TV canvas
    const isVideoCasting =
      state.cast.engine === 'QSD' ||
      state.cast.engine === 'AP_MIRROR' ||
      state.cast.engine === 'AP_VIDEO';

    el.tvCastLayer.hidden = !isVideoCasting;
    el.tvReconnectOverlay.hidden = !state.cast.graceActive;
    el.tvGraceCountdown.textContent = String(state.cast.graceSeconds);

    if (isVideoCasting) {
      if (state.cast.engine === 'QSD') {
        const winInfo = getSelectedAppWindow();
        const modeLabel = state.cast.mode === 'extend'
          ? `扩展副屏 (${state.cast.resolution === '4k_hidpi' ? '4K HiDPI' : state.cast.resolution === '4k60' ? '4K@60fps' : '1080p@60fps'})`
          : state.cast.mode === 'app_window'
            ? `应用窗口共享 (${winInfo.app} · ${winInfo.title})`
            : '屏幕镜像';
        const audioLabel = state.cast.audioToTv
          ? (state.cast.mode === 'app_window' ? `仅转发 ${winInfo.app} 隐私音频` : '声音经电视播放')
          : '声音留在本机';
        const pipelineNote = state.cast.mode === 'app_window'
          ? `// SCContentFilter(desktopIndependentWindow: ${winInfo.app}) -> NV12 60fps (${winInfo.res})<br>// CATapDescription(stereoMixdownOfProcesses: [${winInfo.app}]) · 隔离其他应用通知音<br>`
          : `// CGVirtualDisplay (macOS 14.2+) -> ScreenCaptureKit (NV12 60fps)<br>// VideoToolbox HEVC Zero-B-Frame -> quickscreen-core UDP :7891<br>`;
        el.tvCastSurface.innerHTML = `
          <div class="cast-demo-desktop">
            <div class="cast-demo-window">
              <h4>QuickScreen Direct · ${modeLabel}</h4>
              <p>来源：${state.cast.casterName} · ${audioLabel} · 全程零水印纯净画面</p>
              <div class="cast-code-lines">
                ${pipelineNote}// Glass-to-Glass Latency: 22 ms · Dropped Frames: 0
              </div>
            </div>
          </div>`;
      } else if (state.cast.engine === 'AP_MIRROR') {
        el.tvCastSurface.innerHTML = `
          <div class="cast-demo-desktop">
            <div class="cast-demo-window">
              <h4>AirPlay 屏幕镜像 · UxPlay JNI + MediaCodec 硬解</h4>
              <p>来源：${state.cast.casterName} · 同步系统画面与 ALAC/AAC 伴音</p>
            </div>
          </div>`;
      } else if (state.cast.engine === 'AP_VIDEO') {
        el.tvCastSurface.innerHTML = `
          <div class="cast-demo-desktop">
            <div class="cast-demo-window">
              <h4>AirPlay HLS 视频独立直投 · Media3 ExoPlayer</h4>
              <p>手机端已可锁屏或切后台 · 电视遥控器可控制播放/暂停/快进 10s</p>
              <div class="cast-code-lines">▶ 正在播放 4K HDR 演示片 · 01:14 / 04:30 [=========>---------]</div>
            </div>
          </div>`;
      }
    }

    // Header & Mobile summary sync
    const statusMap = {
      IDLE: '待机中',
      QSD: `投屏中 (${getCastModeDisplayName()})`,
      AP_MIRROR: 'AirPlay 镜像中',
      AP_VIDEO: 'AirPlay 视频直投中',
      AP_AUDIO: 'AirPlay 纯音频播放中'
    };
    el.headerRoomSync.textContent = `${state.roomName} · ${statusMap[state.cast.engine]}`;
    el.tvLiveMetrics.textContent =
      `Logo ${state.brand.logoHeightDp}dp · 名称 ${state.brand.titleFontSizeSp}sp · 时间 ${state.timeFontSizeSp}sp · 日期 ${state.dateFontSizeSp}sp · 房间 ${state.roomFontSizeSp}sp · ${state.infoAlign === 'center' ? '居中' : '居左'}`;

    if (state.cast.engine === 'IDLE') {
      el.phoneCastSummary.textContent = '当前空闲 · 等待投屏';
      el.phoneForceDisconnect.hidden = true;
    } else {
      el.phoneCastSummary.textContent = `${state.cast.casterName} · ${statusMap[state.cast.engine]}`;
      el.phoneForceDisconnect.hidden = false;
    }
  }

  function renderMacTab() {
    const devices = [
      {
        id: 'tv-live',
        room: state.roomName,
        org: state.brand.companyName || 'QuickScreen TV',
        ip: state.lanIp,
        rtt: '18 ms',
        live: true
      },
      {
        id: 'tv-room-2',
        room: '501 凌云报告厅',
        org: 'Wujie Studio',
        ip: '192.168.1.92',
        rtt: '24 ms',
        live: false
      },
      {
        id: 'tv-home',
        room: '客厅 4K OLED 电视',
        org: 'Home Living',
        ip: '192.168.1.105',
        rtt: '12 ms',
        live: false
      }
    ];

    const listEl = document.getElementById('mac-device-list');
    const popListEl = document.getElementById('popover-device-list');
    listEl.innerHTML = '';
    popListEl.innerHTML = '';

    const selected = devices.find((d) => d.id === state.macSelectedDeviceId) || devices[0];

    devices.forEach((dev) => {
      const card = document.createElement('button');
      card.type = 'button';
      card.className = `mac-device-card${dev.id === selected.id ? ' is-selected' : ''}`;
      card.innerHTML = `
        <div>
          <strong>${dev.room}</strong>
          <span>${dev.org} · ${dev.ip}</span>
        </div>
        <span class="device-rtt tabular">${dev.rtt}</span>`;
      card.addEventListener('click', () => {
        state.macSelectedDeviceId = dev.id;
        renderMacTab();
      });
      listEl.appendChild(card);

      const popBtn = document.createElement('button');
      popBtn.type = 'button';
      popBtn.className = `popover-dev-btn${dev.id === selected.id ? ' is-selected' : ''}`;
      popBtn.innerHTML = `<span>${dev.room}</span><span class="tabular">${dev.rtt}</span>`;
      popBtn.addEventListener('click', () => {
        state.macSelectedDeviceId = dev.id;
        renderMacTab();
      });
      popListEl.appendChild(popBtn);
    });

    document.getElementById('mac-selected-room').textContent = selected.room;
    document.getElementById('mac-selected-meta').textContent =
      `${selected.org} · ${selected.ip} · 支持 4K60 HEVC`;

    // Sync mode buttons
    document.querySelectorAll('[data-mac-mode]').forEach((btn) => {
      btn.classList.toggle('is-active', btn.dataset.macMode === state.cast.mode);
    });
    document.getElementById('mac-mirror-opts').hidden = state.cast.mode !== 'mirror';
    document.getElementById('mac-extend-opts').hidden = state.cast.mode !== 'extend';
    document.getElementById('mac-window-opts').hidden = state.cast.mode !== 'app_window';

    const winInfo = getSelectedAppWindow();
    const audioSubcopy = document.getElementById('mac-audio-subcopy');
    if (audioSubcopy) {
      audioSubcopy.textContent = state.cast.mode === 'app_window'
        ? `隐私安全：通过 CATapDescription(stereoMixdownOfProcesses:) 仅转发 ${winInfo.app} 声音，屏蔽其他应用提示音`
        : '开启后通过 CATapDescription 自动静音 Mac 扬声器，断开即恢复';
    }

    // Sync audio toggles
    document.getElementById('mac-audio-toggle').checked = state.cast.audioToTv;
    document.getElementById('popover-audio-toggle').checked = state.cast.audioToTv;
    document.getElementById('mac-dual-audio').checked = state.cast.dualAudio;

    const isQsdActive = state.cast.engine === 'QSD';
    const speakerStatus = document.getElementById('mac-speaker-status');
    if (isQsdActive && state.cast.audioToTv && !state.cast.dualAudio) {
      speakerStatus.textContent = state.cast.mode === 'app_window'
        ? `隐私音频：仅 ${winInfo.app} 走电视 (其他应用留本机)`
        : '本机扬声器：已自动静音 (声音走电视)';
    } else if (isQsdActive && state.cast.audioToTv && state.cast.dualAudio) {
      speakerStatus.textContent = state.cast.mode === 'app_window'
        ? `${winInfo.app} 音频双端同步发声`
        : '本机扬声器：双端同步发声';
    } else {
      speakerStatus.textContent = '本机扬声器：正常';
    }

    document.getElementById('menubar-cast-dot').hidden = !isQsdActive;
    document.getElementById('popover-state-label').textContent = isQsdActive
      ? (state.cast.mode === 'extend' ? '扩展副屏中' : state.cast.mode === 'app_window' ? '窗口共享中' : '镜像中')
      : '待机';

    const mainCastBtn = document.getElementById('btn-mac-cast-toggle');
    const popCastBtn = document.getElementById('btn-popover-cast');
    if (isQsdActive) {
      mainCastBtn.textContent = '断开 QuickScreen 投屏';
      mainCastBtn.classList.add('is-danger');
      popCastBtn.textContent = '断开连接';
      popCastBtn.classList.add('is-danger');
    } else {
      mainCastBtn.textContent = state.cast.mode === 'extend'
        ? '开始扩展副屏投屏'
        : state.cast.mode === 'app_window'
          ? `共享「${winInfo.app}」窗口`
          : '开始镜像屏幕投屏';
      mainCastBtn.classList.remove('is-danger');
      popCastBtn.textContent = `连接到 ${selected.room}`;
      popCastBtn.classList.remove('is-danger');
    }

    document.getElementById('mac-telemetry').hidden = !isQsdActive;
  }

  function renderIosTab() {
    const map = {
      IDLE: { card: 'eng-idle', title: '当前电视状态：IDLE 待机展示中', desc: `正在待机展示「${state.brand.companyName} · ${state.roomName}」三套可选布局与左下角配置二维码。` },
      AP_MIRROR: { card: 'eng-ap-mirror', title: '当前电视状态：AirPlay 屏幕镜像中', desc: `UxPlay JNI 接收来自「${state.cast.casterName}」的 H.264/HEVC 镜像帧，零拷贝直出 MediaCodec 硬解渲染。` },
      AP_VIDEO: { card: 'eng-ap-video', title: '当前电视状态：AirPlay HLS 视频直投中', desc: `Media3 ExoPlayer 独立拉流播放 HLS 视频；iPhone 已可息屏，电视遥控器支持暂停、快进 10 秒与返回退出。` },
      AP_AUDIO: { card: 'eng-ap-audio', title: '当前电视状态：AirPlay 纯音频 (RAOP) 播放中', desc: `低延迟 AudioTrack 正在播放 Apple Music 音频流，待机画面保留并在角落显示曲目封面与歌名。` },
      QSD: { card: 'eng-qsd', title: '当前电视状态：QuickScreen Direct 桌面投屏中', desc: `Rust quickscreen-core 正在接收「${state.cast.casterName}」的 ${getCastModeDisplayName()} 低延迟流。` }
    };

    document.querySelectorAll('.engine-card').forEach((c) => c.classList.remove('is-active'));
    const active = map[state.cast.engine] || map.IDLE;
    const activeCard = document.getElementById(active.card);
    if (activeCard) activeCard.classList.add('is-active');

    document.getElementById('ios-btn-mirror').classList.toggle('is-active', state.cast.engine === 'AP_MIRROR');
    document.getElementById('ios-btn-hls').classList.toggle('is-active', state.cast.engine === 'AP_VIDEO');
    document.getElementById('ios-btn-raop').classList.toggle('is-active', state.cast.engine === 'AP_AUDIO');

    document.getElementById('ios-preview-title').textContent = active.title;
    document.getElementById('ios-preview-stage').innerHTML = `
      <strong>发现设备名：${state.roomName}</strong>
      <p style="margin:0;color:#94a3b8;font-size:0.875rem;">${active.desc}</p>`;
  }

  function renderAll() {
    updateClocks();
    renderTv();
    renderWallpaperGallery();
    renderMacTab();
    renderIosTab();
  }

  // ==================== CASTING & PREEMPTION ACTIONS ====================
  function startMacCast(skipPinCheck = false) {
    if (state.security.castPinEnabled && !skipPinCheck) {
      document.getElementById('pin-hint-val').textContent = state.security.castPin;
      document.getElementById('input-pin-challenge').value = '';
      document.getElementById('pin-error-msg').hidden = true;
      document.getElementById('pin-modal').hidden = false;
      document.getElementById('input-pin-challenge').focus();
      return;
    }

    state.cast.engine = 'QSD';
    state.cast.casterName = "Danny's MacBook Pro";
    state.cast.graceActive = false;
    clearInterval(graceInterval);

    const modeName = getCastModeDisplayName();
    const winInfo = getSelectedAppWindow();
    const audioDetail = !state.cast.audioToTv
      ? '声音保留在本机'
      : state.cast.mode === 'app_window'
        ? `仅转发 ${winInfo.app} 单应用隐私音频`
        : '声音走电视 (Mac 已自动静音)';
    showTvToast(`已连接 · ${state.cast.casterName} (${modeName})`);
    document.getElementById('mac-feedback-line').textContent =
      `已通过 QuickScreen Direct 连接到「${state.roomName}」· 模式：${modeName}${state.cast.mode === 'app_window' ? ` (${winInfo.app})` : ''} · ${audioDetail}`;
    renderAll();
  }

  function stopCast(reasonToast) {
    state.cast.engine = 'IDLE';
    state.cast.casterName = '';
    state.cast.graceActive = false;
    clearInterval(graceInterval);
    if (reasonToast) showTvToast(reasonToast);
    document.getElementById('mac-feedback-line').textContent =
      '投屏已断开，Mac 本机扬声器与虚拟显示器已安全还原。';
    renderAll();
  }

  // ==================== WIRE UP TOP-LEVEL ACCESSIBLE TABS ====================
  const topTabs = Array.from(document.querySelectorAll('.studio-tablist [role="tab"]'));
  function activateTopTab(tab) {
    topTabs.forEach((t) => {
      const selected = t === tab;
      t.setAttribute('aria-selected', String(selected));
      t.tabIndex = selected ? 0 : -1;
      const panel = document.getElementById(t.dataset.panel);
      if (panel) panel.hidden = !selected;
    });
  }

  topTabs.forEach((tab, idx) => {
    tab.addEventListener('click', () => activateTopTab(tab));
    tab.addEventListener('keydown', (e) => {
      if (e.key === 'ArrowRight') {
        e.preventDefault();
        const next = topTabs[(idx + 1) % topTabs.length];
        next.focus();
        activateTopTab(next);
      } else if (e.key === 'ArrowLeft') {
        e.preventDefault();
        const prev = topTabs[(idx - 1 + topTabs.length) % topTabs.length];
        prev.focus();
        activateTopTab(prev);
      }
    });
  });

  // Mobile Subtabs
  const mobileSubtabs = Array.from(document.querySelectorAll('.phone-subtabs [role="tab"]'));
  mobileSubtabs.forEach((tab) => {
    tab.addEventListener('click', () => {
      mobileSubtabs.forEach((t) => {
        const selected = t === tab;
        t.setAttribute('aria-selected', String(selected));
        document.getElementById(t.dataset.subtab).hidden = !selected;
      });
    });
  });

  // ==================== WIRE UP TAB 1 LIVE CONTROLS ====================
  // Logo visibility & presets & upload
  document.getElementById('toggle-logo-visible').addEventListener('change', (e) => {
    state.brand.logoVisible = e.target.checked;
    renderAll();
  });

  document.querySelectorAll('[data-logo-preset]').forEach((btn) => {
    btn.addEventListener('click', () => {
      state.brand.logoPreset = btn.dataset.logoPreset;
      state.brand.logoCustomUrl = null;
      state.brand.logoVisible = true;
      document.getElementById('toggle-logo-visible').checked = true;
      document.querySelectorAll('[data-logo-preset]').forEach((b) =>
        b.classList.toggle('is-active', b === btn)
      );
      renderAll();
    });
  });

  document.getElementById('input-logo-upload').addEventListener('change', (e) => {
    const file = e.target.files && e.target.files[0];
    if (!file) return;
    const url = URL.createObjectURL(file);
    state.brand.logoCustomUrl = url;
    state.brand.logoVisible = true;
    document.getElementById('toggle-logo-visible').checked = true;
    document.querySelectorAll('[data-logo-preset]').forEach((b) => b.classList.remove('is-active'));
    showTvToast('已上传新公司 Logo，大屏已实时生效');
    renderAll();
  });

  // Sliders: Logo Size, Company Name Font Size, Interval
  const sliderLogoSize = document.getElementById('slider-logo-size');
  const outLogoSize = document.getElementById('out-logo-size');
  sliderLogoSize.addEventListener('input', () => {
    syncSlider(sliderLogoSize);
    state.brand.logoHeightDp = Number(sliderLogoSize.value);
    outLogoSize.textContent = `${state.brand.logoHeightDp} dp`;
    renderTv();
  });

  const sliderTitleSize = document.getElementById('slider-title-size');
  const outTitleSize = document.getElementById('out-title-size');
  sliderTitleSize.addEventListener('input', () => {
    syncSlider(sliderTitleSize);
    state.brand.titleFontSizeSp = Number(sliderTitleSize.value);
    outTitleSize.textContent = `${state.brand.titleFontSizeSp} sp`;
    renderTv();
  });

  const sliderRoomSize = document.getElementById('slider-room-size');
  const outRoomSize = document.getElementById('out-room-size');
  sliderRoomSize.addEventListener('input', () => {
    syncSlider(sliderRoomSize);
    state.roomFontSizeSp = Number(sliderRoomSize.value);
    outRoomSize.textContent = `${state.roomFontSizeSp} sp`;
    renderTv();
  });

  const sliderTimeSize = document.getElementById('slider-time-size');
  const outTimeSize = document.getElementById('out-time-size');
  sliderTimeSize.addEventListener('input', () => {
    syncSlider(sliderTimeSize);
    state.timeFontSizeSp = Number(sliderTimeSize.value);
    outTimeSize.textContent = `${state.timeFontSizeSp} sp`;
    renderTv();
  });

  const sliderDateSize = document.getElementById('slider-date-size');
  const outDateSize = document.getElementById('out-date-size');
  sliderDateSize.addEventListener('input', () => {
    syncSlider(sliderDateSize);
    state.dateFontSizeSp = Number(sliderDateSize.value);
    outDateSize.textContent = `${state.dateFontSizeSp} sp`;
    renderTv();
  });

  const sliderInterval = document.getElementById('slider-interval');
  const outInterval = document.getElementById('out-interval');
  sliderInterval.addEventListener('input', () => {
    syncSlider(sliderInterval);
    state.intervalSec = Number(sliderInterval.value);
    outInterval.textContent = `${state.intervalSec} 秒`;
    restartSlideshow();
  });

  // Text & Display toggles
  document.getElementById('input-company-name').addEventListener('input', (e) => {
    state.brand.companyName = e.target.value;
    renderAll();
  });

  document.getElementById('input-room-name').addEventListener('input', (e) => {
    state.roomName = e.target.value;
    renderAll();
  });

  document.getElementById('input-welcome-notice').addEventListener('input', (e) => {
    state.welcomeNotice = e.target.value;
    renderTv();
  });

  document.querySelectorAll('input[name="info-align"]').forEach((radio) => {
    radio.addEventListener('change', () => {
      if (radio.checked) {
        state.infoAlign = radio.value;
        renderTv();
      }
    });
  });

  document.getElementById('toggle-clock-24h').addEventListener('change', (e) => {
    state.clock24h = e.target.checked;
    updateClocks();
  });

  document.getElementById('toggle-show-date').addEventListener('change', (e) => {
    state.showDate = e.target.checked;
    updateClocks();
  });

  document.getElementById('toggle-show-wifi').addEventListener('change', (e) => {
    state.showWifi = e.target.checked;
    renderTv();
  });

  document.getElementById('input-wifi-ssid').addEventListener('input', (e) => {
    state.wifiSsid = e.target.value;
    renderTv();
  });

  document.getElementById('input-wifi-pass').addEventListener('input', (e) => {
    state.wifiPass = e.target.value;
    renderTv();
  });

  document.getElementById('toggle-show-code').addEventListener('change', (e) => {
    state.showQuickCode = e.target.checked;
    renderTv();
  });

  // Layout & Theme controls
  document.querySelectorAll('[data-layout-quick]').forEach((btn) => {
    btn.addEventListener('click', () => {
      state.layout = btn.dataset.layoutQuick;
      renderTv();
    });
  });

  document.querySelectorAll('input[name="tv-layout"]').forEach((radio) => {
    radio.addEventListener('change', () => {
      if (radio.checked) {
        state.layout = radio.value;
        renderTv();
      }
    });
  });

  document.querySelectorAll('input[name="tv-theme"]').forEach((radio) => {
    radio.addEventListener('change', () => {
      if (radio.checked) {
        state.theme = radio.value;
        renderTv();
      }
    });
  });

  document.querySelectorAll('input[name="poster-fit"]').forEach((radio) => {
    radio.addEventListener('change', () => {
      if (radio.checked) {
        state.posterFit = radio.value;
        renderTv();
      }
    });
  });

  document.getElementById('input-poster-upload').addEventListener('change', (e) => {
    const files = Array.from(e.target.files || []);
    if (!files.length) return;
    files.forEach((f) => {
      const url = URL.createObjectURL(f);
      state.wallpapers.push({
        id: `wp-custom-${Date.now()}-${Math.random()}`,
        label: f.name.slice(0, 12),
        bg: `url("${url}")`
      });
    });
    state.activeWallpaperIdx = state.wallpapers.length - 1;
    showTvToast(`已压缩上传 ${files.length} 张图片，电视大屏已刷新`);
    renderAll();
  });

  // Security controls
  document.getElementById('toggle-cast-pin').addEventListener('change', (e) => {
    state.security.castPinEnabled = e.target.checked;
    renderTv();
  });

  document.getElementById('input-pin-code').addEventListener('input', (e) => {
    state.security.castPin = e.target.value.replace(/\D/g, '').slice(0, 4) || '4829';
    renderTv();
  });

  document.getElementById('btn-regen-pin').addEventListener('click', () => {
    const pin = String(Math.floor(1000 + Math.random() * 9000));
    state.security.castPin = pin;
    document.getElementById('input-pin-code').value = pin;
    renderTv();
  });

  document.querySelectorAll('input[name="preempt-policy"]').forEach((radio) => {
    radio.addEventListener('change', () => {
      if (radio.checked) state.security.preemptPolicy = radio.value;
    });
  });

  document.getElementById('toggle-hide-qr').addEventListener('change', (e) => {
    state.security.hideQr = e.target.checked;
    renderTv();
  });

  document.getElementById('toggle-admin-lock').addEventListener('change', (e) => {
    state.security.adminLockEnabled = e.target.checked;
    document.getElementById('btn-test-lock').hidden = !e.target.checked;
  });

  document.getElementById('btn-test-lock').addEventListener('click', () => {
    document.getElementById('phone-lock-screen').hidden = false;
    document.getElementById('phone-content').hidden = true;
  });

  document.getElementById('btn-unlock-admin').addEventListener('click', () => {
    const val = document.getElementById('input-unlock-pwd').value;
    if (val === '1234' || !val) {
      document.getElementById('phone-lock-screen').hidden = true;
      document.getElementById('phone-content').hidden = false;
      document.getElementById('input-unlock-pwd').value = '';
    }
  });

  document.getElementById('phone-force-disconnect').addEventListener('click', () => {
    stopCast('管理员已从手机端断开当前投屏');
  });

  // Ops controls
  document.getElementById('toggle-oled-shift').addEventListener('change', (e) => {
    state.system.oledShift = e.target.checked;
    renderTv();
  });

  const opsFeedback = document.getElementById('ops-feedback');
  document.getElementById('btn-export-backup').addEventListener('click', () => {
    opsFeedback.textContent = '已生成 quickscreen-backup.qsbackup.zip（含配置、Logo 与图库）';
  });
  document.getElementById('btn-import-backup').addEventListener('click', () => {
    opsFeedback.textContent = '已导入配置包并保留本机房间名，品牌与布局已同步完成';
    showTvToast('已通过配置包完成大屏样式克隆');
  });
  document.getElementById('btn-check-release').addEventListener('click', () => {
    opsFeedback.textContent = '当前 v1.0.0 已是最新 GitHub Release 版本';
  });
  document.getElementById('btn-upload-apk').addEventListener('click', () => {
    opsFeedback.textContent = '局域网上传 QuickScreen-TV-universal.apk：100%，已呼起 TV 安装器';
    showTvToast('收到局域网新版 APK，等待确认安装');
  });

  // TV Remote Drawer & Simulation Buttons
  const remoteDrawer = document.getElementById('tv-remote-drawer');
  document.getElementById('sim-remote-menu').addEventListener('click', () => {
    remoteDrawer.hidden = !remoteDrawer.hidden;
  });
  document.getElementById('btn-close-drawer').addEventListener('click', () => {
    remoteDrawer.hidden = true;
  });
  document.getElementById('drawer-toggle-qr').addEventListener('click', () => {
    state.security.hideQr = !state.security.hideQr;
    document.getElementById('toggle-hide-qr').checked = state.security.hideQr;
    renderTv();
  });
  document.getElementById('drawer-disconnect').addEventListener('click', () => {
    remoteDrawer.hidden = true;
    stopCast('已通过电视遥控器断开当前投屏');
  });
  document.getElementById('drawer-reset-pwd').addEventListener('click', () => {
    state.security.adminLockEnabled = false;
    document.getElementById('toggle-admin-lock').checked = false;
    document.getElementById('btn-test-lock').hidden = true;
    document.getElementById('phone-lock-screen').hidden = true;
    document.getElementById('phone-content').hidden = false;
    remoteDrawer.hidden = true;
    showTvToast('已重置网页管理员密码，扫码已恢复免密进入');
  });
  document.getElementById('drawer-toggle-oled').addEventListener('click', () => {
    state.system.oledShift = !state.system.oledShift;
    document.getElementById('toggle-oled-shift').checked = state.system.oledShift;
    renderTv();
  });

  document.getElementById('sim-toggle-cast').addEventListener('click', () => {
    if (state.cast.engine === 'IDLE') {
      startMacCast(true);
    } else {
      stopCast('已返回待机展示画面');
    }
  });

  document.getElementById('sim-wifi-drop').addEventListener('click', () => {
    if (state.cast.engine !== 'QSD') {
      startMacCast(true);
    }
    state.cast.graceActive = true;
    state.cast.graceSeconds = 15;
    renderTv();
    clearInterval(graceInterval);
    graceInterval = setInterval(() => {
      state.cast.graceSeconds -= 1;
      if (state.cast.graceSeconds <= 11) {
        clearInterval(graceInterval);
        state.cast.graceActive = false;
        showTvToast('Wi-Fi 已恢复，虚拟副屏无感重连成功（窗口布局完好）');
        renderTv();
      } else {
        renderTv();
      }
    }, 1000);
  });

  // ==================== WIRE UP TAB 2: MACOS CLIENT ====================
  document.getElementById('btn-mac-popover').addEventListener('click', (e) => {
    const pop = document.getElementById('mac-popover');
    pop.hidden = !pop.hidden;
    e.currentTarget.classList.toggle('is-active', !pop.hidden);
    e.currentTarget.setAttribute('aria-expanded', String(!pop.hidden));
  });

  document.querySelectorAll('[data-mac-mode]').forEach((btn) => {
    btn.addEventListener('click', () => {
      state.cast.mode = btn.dataset.macMode;
      if (state.cast.engine === 'QSD') {
        showTvToast(`已热切换为：${getCastModeDisplayName()}`);
      }
      renderAll();
    });
  });

  document.getElementById('select-extend-res').addEventListener('change', (e) => {
    state.cast.resolution = e.target.value;
    renderAll();
  });

  document.getElementById('select-app-window').addEventListener('change', (e) => {
    state.cast.appWindow = e.target.value;
    if (state.cast.engine === 'QSD' && state.cast.mode === 'app_window') {
      const winInfo = getSelectedAppWindow();
      showTvToast(`已切换共享窗口：${winInfo.app} (${winInfo.title})`);
    }
    renderAll();
  });

  const handleAudioToggle = (checked) => {
    state.cast.audioToTv = checked;
    if (state.cast.engine === 'QSD') {
      showTvToast(checked ? '声音已切换至 QuickScreen 电视播放' : '声音已切回电脑本机扬声器');
    }
    renderAll();
  };

  document.getElementById('mac-audio-toggle').addEventListener('change', (e) => handleAudioToggle(e.target.checked));
  document.getElementById('popover-audio-toggle').addEventListener('change', (e) => handleAudioToggle(e.target.checked));
  document.getElementById('mac-dual-audio').addEventListener('change', (e) => {
    state.cast.dualAudio = e.target.checked;
    renderMacTab();
  });

  const handleMacCastToggle = () => {
    if (state.cast.engine === 'QSD') {
      stopCast('Mac 客户端已主动断开投屏');
    } else {
      startMacCast(false);
    }
  };
  document.getElementById('btn-mac-cast-toggle').addEventListener('click', handleMacCastToggle);
  document.getElementById('btn-popover-cast').addEventListener('click', handleMacCastToggle);

  document.getElementById('btn-sim-preempt').addEventListener('click', () => {
    if (state.security.preemptPolicy === 'last_wins') {
      state.cast.engine = 'AP_MIRROR';
      state.cast.casterName = "Alice's iPhone 17";
      showTvToast('后投抢占：已切换为 Alice 的 iPhone 屏幕镜像');
      document.getElementById('mac-feedback-line').textContent =
        '收到 PREEMPTED 通知：你的投屏已由 Alice 的设备接管，本机虚拟副屏与声音已安全还原。';
      renderAll();
    } else {
      document.getElementById('mac-feedback-line').textContent =
        '当前电视处于「先到先得锁定」模式：同事的新投屏请求已被拒绝，你的副屏不受干扰。';
      showTvToast('已拦截新连接请求（当前启用先到先得锁）');
    }
  });

  // Quick-Connect Modal
  document.getElementById('btn-open-quickcode').addEventListener('click', () => {
    document.getElementById('quickcode-modal').hidden = false;
    document.getElementById('input-quickcode').focus();
  });
  document.getElementById('btn-cancel-qc').addEventListener('click', () => {
    document.getElementById('quickcode-modal').hidden = true;
  });
  document.getElementById('btn-confirm-qc').addEventListener('click', () => {
    const val = document.getElementById('input-quickcode').value.trim();
    document.getElementById('quickcode-modal').hidden = true;
    state.macSelectedDeviceId = 'tv-live';
    document.getElementById('mac-feedback-line').textContent =
      `已解析快连码/地址 ${val || state.quickCode} -> ${state.lanIp}:${state.controlPort}（原型模拟连接，仅作演示）。`;
    startMacCast(false);
  });

  // PIN Modal
  document.getElementById('btn-cancel-pin').addEventListener('click', () => {
    document.getElementById('pin-modal').hidden = true;
  });
  document.getElementById('btn-confirm-pin').addEventListener('click', () => {
    const entered = document.getElementById('input-pin-challenge').value.trim();
    if (entered === state.security.castPin) {
      document.getElementById('pin-modal').hidden = true;
      startMacCast(true);
    } else {
      document.getElementById('pin-error-msg').hidden = false;
    }
  });

  // ==================== WIRE UP TAB 3: IOS AIRPLAY ====================
  document.getElementById('ios-btn-mirror').addEventListener('click', () => {
    state.cast.engine = 'AP_MIRROR';
    state.cast.casterName = "Danny's iPhone";
    showTvToast(`已连接 · ${state.cast.casterName} (AirPlay 镜像)`);
    renderAll();
  });

  document.getElementById('ios-btn-hls').addEventListener('click', () => {
    state.cast.engine = 'AP_VIDEO';
    state.cast.casterName = "Danny's iPhone (Safari)";
    showTvToast('AirPlay 视频直投 · ExoPlayer 已接管播放');
    renderAll();
  });

  document.getElementById('ios-btn-raop').addEventListener('click', () => {
    state.cast.engine = 'AP_AUDIO';
    state.cast.casterName = "Danny's iPhone (Apple Music)";
    showTvToast('AirPlay 纯音频 (RAOP) 播放中');
    renderAll();
  });

  document.getElementById('ios-btn-stop').addEventListener('click', () => {
    stopCast('iOS 已停止 AirPlay 隔空播放');
  });

  // ==================== SLIDESHOW & INITIALIZATION ====================
  function restartSlideshow() {
    clearInterval(slideshowTimer);
    slideshowTimer = setInterval(() => {
      if (state.cast.engine === 'IDLE' && state.wallpapers.length > 1) {
        state.activeWallpaperIdx = (state.activeWallpaperIdx + 1) % state.wallpapers.length;
        renderTv();
        renderWallpaperGallery();
      }
    }, Math.max(5, state.intervalSec) * 1000);
  }

  el.tvQrMatrix.innerHTML = buildQrSvg();
  [sliderLogoSize, sliderTitleSize, sliderRoomSize, sliderTimeSize, sliderDateSize, sliderInterval].forEach(syncSlider);
  renderAll();
  setInterval(updateClocks, 15000);
  restartSlideshow();
})();
