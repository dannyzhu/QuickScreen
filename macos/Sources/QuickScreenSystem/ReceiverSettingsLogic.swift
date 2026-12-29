extension MacReceiver {
    static let receiverPageLogic = #"""
    (() => {
      'use strict';
      const token = location.hash.slice(1);
      history.replaceState(null, '', '/');
      const id = x => document.getElementById(x);
      const all = selector => [...document.querySelectorAll(selector)];
      const tr = (zh, en) => id('language').value === 'en' ? en : zh;
      let saved = null, online = null;
      id('language').value = navigator.language.toLowerCase().startsWith('zh') ? 'zh-CN' : 'en';
      const scheme = matchMedia('(prefers-color-scheme:dark)');
      function theme() {
        const selected = id('theme').value;
        document.documentElement.dataset.theme = selected === 'system' ? (scheme.matches ? 'dark' : 'light') : selected;
      }
      id('theme').onchange = theme;
      scheme.onchange = theme;
      const tabs = all('[role=tab]');
      function activate(tab) {
        tabs.forEach(t => {
          const active = t === tab;
          t.setAttribute('aria-selected', String(active));
          t.tabIndex = active ? 0 : -1;
          id(t.getAttribute('aria-controls')).hidden = !active;
        });
        window.scrollTo(0, 0);
      }
      function navigate(event, items) {
        let index = items.indexOf(event.currentTarget);
        switch (event.key) {
          case 'ArrowLeft':
          case 'ArrowUp':
            index--;
            break;
          case 'ArrowRight':
          case 'ArrowDown':
            index++;
            break;
          case 'Home':
            index = 0;
            break;
          case 'End':
            index = items.length - 1;
            break;
          default: return;
        }
        event.preventDefault();
        const item = items[(index + items.length) % items.length];
        item.focus();
        item.click();
      }
      for (const tab of tabs) {
        tab.onclick = () => activate(tab);
        tab.onkeydown = event => navigate(event, tabs);
      }
      activate(tabs[0]);
      function showPreview(show) {
        id('previewArea').hidden = !show;
        id('previewToggle').setAttribute('aria-pressed', show);
        if (show && innerWidth < 1150)
          window.scrollTo(0, 0);
      }
      showPreview(innerWidth >= 1150);
      id('previewToggle').onclick = () => showPreview(id('previewArea').hidden);
      const sliders = all('[data-slider]');
      for (const group of sliders) {
        const [min, max, start] = group.dataset.range.split(' ');
        const label = document.createElement('label');
        label.htmlFor = group.dataset.slider;
        label.textContent = group.textContent;
        label.dataset.en = group.dataset.en;
        delete group.dataset.en;
        const head = document.createElement('div'), reading = document.createElement('span');
        head.className = 'slider-head';
        reading.className = 'mono';
        head.append(label, reading);
        const input = document.createElement('input');
        Object.assign(input, { type: 'range', id: label.htmlFor, min, max, defaultValue: start });
        group.className = 'slider-group';
        group.replaceChildren(head, input);
      }
      const groups = all('[data-group]');
      for (const group of groups) {
        const buttons = [...group.children];
        for (const button of buttons) {
          button.onclick = () => {
            const target = id(group.dataset.group);
            if (target.type === 'checkbox')
              target.checked = button.dataset.value === 'true';
            else
              target.value = button.dataset.value;
            target.dispatchEvent(new Event('input', { bubbles: true }));
          };
          button.onkeydown = event => navigate(event, buttons);
        }
      }
      id('resetPanel').onclick = () => {
        for (const slider of all('#panelControls input'))
          slider.value = slider.defaultValue;
        message = '';
        render();
      };
      id('prefs').addEventListener('invalid', event => {
        const section = event.target.closest('[role=tabpanel]');
        if (section?.hidden)
          activate(id(section.getAttribute('aria-labelledby')));
        const details = event.target.closest('details');
        if (details)
          details.open = true;
      }, true);
      function translate() {
        document.documentElement.lang = id('language').value;
        for (const el of all('[data-en]')) {
          if (!el.dataset.zh)
            el.dataset.zh = el.textContent;
          el.textContent = tr(el.dataset.zh, el.dataset.en);
        }
        document.title = tr('QuickScreen 大屏配置台', 'QuickScreen • Receiver settings');
        render();
      }
      id('language').onchange = () => { translate(); wallpaperRows(); };
      // Preview uses the same 960 × 540 logical canvas as the standby view.
      function preview(restricted) {
        for (const slider of sliders) {
          const unit = slider.dataset.unit;
          slider.querySelector('.mono').textContent = value(slider.dataset.slider) + (unit === '%' ? '' : ' ') + unit;
        }
        for (const group of groups) {
          for (const button of group.children) {
            const active = String(value(group.dataset.group)) === button.dataset.value;
            button.setAttribute('aria-checked', String(active));
            button.tabIndex = active ? 0 : -1;
          }
        }
        const dp = key => value(key) / 9.6 + 'cqw';
        const pane = Math.max(110, value('panelWidthPct') * 9.6 - value('panelMarginLeftDp') - value('panelMarginRightDp'));
        const poster = id('previewBackdrop');
        const meeting = value('template') === 'meeting';
        const immersive = value('template') === 'minimal';
        const builtIn = !saved?.wallpaperIDs?.length;
        id('wallpaperList').hidden = builtIn && !immersive;
        if (builtIn) poster.hidden = !immersive || !poster.hasAttribute('src');
        const left = 100 - value('panelWidthPct') - 3.75;
        Object.assign(poster.style, {
          inset: immersive ? '0' : '3.75cqw auto auto 3.75cqw',
          borderRadius: immersive ? 0 : '2.5cqw',
          height: immersive ? '100%' : '48.75cqw',
          width: immersive ? '100%' : left+'%'
        });
        const color = value('cardTheme');
        const light = color === 'light' || (color === 'auto' && !poster.hidden && poster.dataset.light === 'true');
        const center = value('infoAlign') === 'center';
        const panel = id('panel');
        panel.classList.toggle('light', light);
        Object.assign(panel.style, {
          backgroundColor: 'rgb(' + (light ? '245 249 255' : '10 20 38') + ' / ' + value('panelBgOpacityPct') + '%)',
          color: light ? '#102039' : 'white', alignItems: center ? 'center' : 'flex-start',
          width: pane / 9.6 + 'cqw', right: dp('panelMarginRightDp'),
          top: dp('panelMarginTopDp'), bottom: dp('panelMarginBottomDp')
        });
        id('previewLogo').style.height = dp('logoHeightDp');
        id('previewLogo').hidden = !value('logoVisible') || !id('previewLogo').hasAttribute('src');
        id('previewCompany').textContent = value('companyName');
        id('previewCompany').style.fontSize = dp('titleFontSizeSp');
        id('previewCompany').hidden = !value('companyName');
        id('previewName').style.fontSize = dp('roomFontSizeSp');
        id('previewName').textContent = value('name');
        id('previewTime').style.fontSize = dp('timeFontSizeSp');
        id('previewTime').hidden = !value('standbyClock');
        id('previewDate').style.fontSize = dp('dateFontSizeSp');
        id('previewDate').hidden = !value('standbyDate');
        id('previewTime').textContent = new Date().toLocaleTimeString(id('language').value, { hour: '2-digit', minute: '2-digit', hour12: !value('clock24h') });
        id('previewDate').textContent = new Date().toLocaleDateString(id('language').value, { dateStyle: 'full' });
        id('previewCode').hidden = !value('showQuickCode');
        const code = saved?.quickCode || '•••–•••';
        id('previewCode').textContent = tr('电脑快连码  ', 'Quick Connect  ') + code;
        id('previewNetwork').textContent = saved?.enabled ? tr('局域网已连接', 'Network connected') : tr('接收已关闭', 'Receiving is off');
        id('previewWifi').hidden = !value('showWifiHint') || !value('wifiSsid');
        id('previewWifi').textContent = 'Wi-Fi  ••••';
        id('previewNotice').textContent = value('welcomeNotice');
        id('previewNotice').hidden = !value('welcomeNotice');
        id('preview').dataset.template = value('template');
        id('instructions').hidden = !value('standbyGuide') || (!meeting && !poster.hidden);
        id('instructions').style.width = left+'%';
        const receiver = value('name');
        const airPlay = !restricted && value('airPlay');
        id('previewTitle').textContent = tr(meeting ? '投屏到「' : '连接到「', meeting ? 'Cast to ' : 'Connect to ') + receiver + tr('」','');
        id('guideKind').textContent = meeting ? 'iPhone / iPad · AirPlay' : tr('STEP 1 · 电脑 / 手机投屏','STEP 1 · Desktop or mobile');
        id('guideAction').textContent = meeting
          ? (airPlay ? tr('控制中心 → 屏幕镜像', 'Control Center → Screen Mirroring') : tr('AirPlay 暂不可用', 'AirPlay unavailable'))
          : tr('① 电脑投屏：打开 QuickScreen 选择接收设备','① Select this receiver in QuickScreen');
        id('guideTip').textContent = tr('请连接同一局域网','Connect to the same local network');
        id('secondKind').textContent = meeting ? 'macOS · QuickScreen Direct' : tr('STEP 2 · 大屏海报与运维管理','STEP 2 · Manage the display');
        id('secondAction').textContent = meeting ? tr('一键镜像 / 扩展副屏 / 单窗口共享','Mirror, extend or share a window')
          : tr('② 管理员配置：打开本机接收设置','② Open receiver settings on this Mac');
        id('secondTip').textContent = meeting ? tr('打开 QuickScreen 桌面客户端，选择接收设备。','Choose this display on your computer.')
          : tr('上传企业海报、修改房间名或管理投屏策略。','Upload a poster, rename the room or set casting preferences.');
        id('manual').hidden = !meeting || !value('showQuickCode');
        id('guideCode').textContent = id('previewCode').textContent;
        id('qrImage').style.width = dp('qrSizeDp');
        id('qrText').hidden = !value('qrShowText');
        id('previewQR').hidden = !value('showQR') || !id('qrImage').hasAttribute('src');
        id('instructions').style.bottom = id('previewQR').hidden ? '3.75cqw' : (6.4 + value('qrSizeDp')/9.6) + 'cqw';
        id('presentationHint').hidden = value('presentation') === 'standby';
        id('previewBackdrop').style.objectFit = value('fitMode');
        id('animate').checked = value('wallpaperMotion') !== 'none';
      }
      const originalKeys = ['template', 'wallpaperInterval', 'wallpaperMotion', 'wallpaper4K',
        'wallpaperHDR', 'standbyClock', 'standbyDate', 'standbyGuide'];
      // Only public styling may cross machines. Never clone the receiver identity,
      // access policy, guest network or credentials. v1 templates remain readable.
      const templateKeys = [...originalKeys, 'logoVisible', 'companyName', 'welcomeNotice', 'clock24h',
        'cardTheme', 'infoAlign', 'fitMode', 'showQuickCode', 'qrShowText',
        ...sliders.map(group => group.dataset.slider).filter(key => key !== 'volume' && key !== 'loadingScalePct')];
      function validTemplate(x) {
        if (!x || ![1, 2].includes(x.version))
          return false;
        const keys = x.version === 1 ? originalKeys : templateKeys;
        if (Object.keys(x).length !== keys.length + 1)
          return false;
        return keys.every(key => {
          const input = id(key), v = x[key];
          if (input.type === 'checkbox')
            return typeof v === 'boolean';
          if (key === 'wallpaperInterval')
            return Number.isInteger(v) && (v === 0 || v >= 5 && v <= (x.version === 1 ? 3600 : 300));
          if (input.type === 'range')
            return Number.isInteger(v) && v >= +input.min && v <= +input.max;
          if (input.options)
            return [...input.options].some(o => o.value === v);
          if (input.type === 'hidden')
            return [...groups.find(g => g.dataset.group === key).children].some(btn => btn.dataset.value === v);
          return typeof v === 'string' && v.length <= input.maxLength;
        });
      }
      id('export').onclick = () => {
        const data = { version: 2 };
        for (const key of templateKeys)
          data[key] = value(key);
        if (!validTemplate(data)) {
          id('wallpaperInterval').reportValidity();
          return;
        }
        const link = document.createElement('a');
        link.href = URL.createObjectURL(new Blob([JSON.stringify(data, null, 2)], { type: 'application/json' }));
        link.download = 'QuickScreen-standby.json';
        link.click();
        setTimeout(() => URL.revokeObjectURL(link.href), 30000);
      };
      id('choose').onclick = () => id('import').click();
      id('import').onchange = async (event) => {
        const file = event.target.files[0];
        event.target.value = '';
        if (!file)
          return;
        try {
          if (file.size > 8192)
            throw Error();
          const data = JSON.parse(await file.text());
          if (!validTemplate(data))
            throw Error();
          if (saving || !confirm(tr('替换表单中的待机和壁纸选项？保存设置后才生效。', 'Replace the standby and wallpaper preferences in this form? Save to apply.')))
            return;
          for (const key of data.version === 1 ? originalKeys : templateKeys) {
            if (typeof data[key] === 'boolean')
              id(key).checked = data[key];
            else
              id(key).value = data[key];
          }
          message = '';
          render();
          activate(id('tab-btn-layout'));
        }
        catch {
          message = 'invalid';
          render();
        }
      };
      const displayFields = ['presentation', 'displayMode', 'alwaysOnTop', 'allowDisplaySelection', 'outputScreen'];
      const fields = ['name', 'policy', 'airPlay', 'airPlayResolution', 'airPlayFPS', 'dlna', ...displayFields, 'aspect', 'loadingScalePct', 'volume', 'muted',
        ...templateKeys, 'diagnostics', 'dynamicPin', 'debug', 'keepScreenOn', 'controlPort', 'webPort', 'oledPixelShift', 'customBroadcastName', 'showWifiHint', 'wifiSsid'];
      let saving = false, statusPending = false, message = '', debugState = 'idle';
      const debugMessages = {
        idle: ['勾选后立即生效，待机和投屏时显示。', 'Applies immediately. Visible in standby and while casting.'],
        sending: ['正在更新调试显示…', 'Updating the debug overlay…'],
        enabled: ['已开启调试显示，待机和投屏时可见。', 'Debug overlay on. Visible in standby and while casting.'],
        disabled: ['已关闭调试显示。', 'Debug overlay off.'],
        failed: ['调试显示未更新，已恢复原设置。', 'Could not update the overlay. Previous setting restored.']
      };
      const messages = {
        saving: ['正在保存…', 'Saving…'], saved: ['已保存', 'Saved'], dirty: ['有未保存的修改', 'Unsaved changes'],
        invalid: ['文件无效，请选择 QuickScreen 待机模板。', 'Choose a valid QuickScreen standby template.'],
        failed: ['保存失败，检查设置后重试。', 'Save failed. Review settings and retry.'],
        offline: ['请重试或从 QuickScreen 重新打开设置。', 'Retry or reopen settings in QuickScreen.']
      };
      function value(key) {
        const el = id(key);
        if (el.type === 'checkbox')
          return el.checked;
        if (el.type === 'range' || el.type === 'number')
          return el.valueAsNumber;
        return el.value;
      }
      function patch() {
        const changes = {};
        if (!saved)
          return changes;
        for (const key of fields)
          if (key in saved && value(key) !== saved[key])
            changes[key] = value(key);
        if (id('clear').checked)
          changes.pin = null;
        else if (id('pin').value)
          changes.pin = id('pin').value;
        if (value('clearWifi'))
          changes.wifiPassword = '';
        else if (value('wifiPassword'))
          changes.wifiPassword = value('wifiPassword');
        if (value('showQR') === saved.hideStandbyQr)
          changes.hideStandbyQr = !value('showQR');
        return changes;
      }
      // The legacy fullscreen value means silent standby with a fullscreen window.
      function formData(data) {
        if (data.presentation === 'fullscreen')
          data.presentation = 'silent';
        return data;
      }
      function restoreField(key) {
        const el = id(key);
        if (el.type === 'checkbox')
          el.checked = saved[key];
        else
          el.value = saved[key];
      }
      function screenOptions(data) {
        const el = id('outputScreen'), previous = el.value;
        const options = data.localScreens || [];
        const missing = [...new Set([previous, data.outputScreen])].filter(key =>
          key && key !== 'auto' && key !== 'primary' && !options.some(item => item.id === key));
        const signature = JSON.stringify([options, missing]);
        if (el.dataset.screens === signature) return;
        el.dataset.screens = signature;
        while (el.options.length > 2) el.remove(2);
        for (const item of options) el.add(new Option(item.label, item.id));
        for (const key of missing)
          el.add(new Option(tr('指定显示器已断开', 'Display disconnected'), key));
        el.value = previous;
      }
      function syncDisplay(data) {
        screenOptions(data);
        saved.localScreens = data.localScreens;
        // Keep independent edits, but let Reset restore the latest desktop values.
        for (const key of displayFields) {
          const edited = value(key) !== saved[key];
          saved[key] = data[key];
          if (!edited)
            restoreField(key);
        }
      }
      function restore() {
        id("showQR").checked = !saved?.hideStandbyQr;
        if (!saved)
          return;
        screenOptions(saved);
        for (const key of fields)
          restoreField(key);
        clearSecret();
        render();
      }
      function clearSecret() {
        id('pin').value = '';
        id('clear').checked = false;
        id('wifiPassword').value = '';
        id('clearWifi').checked = false;
      }
      window.addEventListener('pagehide', clearSecret);
      function render() {
        if (online === false) {
          clearSecret();
          discardImages();
        }
        id('connection').dataset.state = online === null ? 'pending' : online ? 'ok' : 'error';
        id('connection').textContent = online === null ? tr('连接中…', 'Connecting…') : online ? tr('本机已连接', 'Connected locally') : tr('连接中断', 'Disconnected');
        id('activity').textContent = !online ? tr('接收状态未知', 'Receiver status unknown') :
          !saved.enabled ? tr('接收已关闭', 'Receiving is off') : saved.busy ? tr('接收服务忙碌', 'Receiver busy') : tr('等待投屏', 'Waiting for a cast');
        id('privacyStop').hidden = !online || !saved?.enabled;
        const name = value('name');
        id('name').setCustomValidity(!name.trim() || new TextEncoder().encode(name).length > 48 || /[\x00-\x1f\x7f]/.test(name)
          ? tr('请输入名称，最多 48 个 UTF-8 字节。', 'Enter a name up to 48 UTF-8 bytes long.') : '');
        id('roomHeading').textContent = saved?.name || 'QuickScreen Mac';
        id('codeBadge').textContent = tr('快连码', 'Code') + ' · ' + (saved?.quickCode || '—');
        id('connection').className = online ? 'pill pill-ok' : 'pill pill-warn';
        id('resolvedName').textContent = saved?.customBroadcastName?.trim() || saved?.name || '—';
        const custom = value('customBroadcastName');
        id('customBroadcastName').setCustomValidity(new TextEncoder().encode(custom).length > 48 || /[\x00-\x1f\x7f]/.test(custom)
          ? tr('最多 48 个 UTF-8 字节。', 'Use up to 48 UTF-8 bytes.') : '');
        id('webPort').setCustomValidity(value('controlPort') === value('webPort')
          ? tr('请使用两个不同的端口。','Choose two different ports.') : '');
        id('activePorts').textContent = !online ? tr('当前端口未知','Active ports unavailable') :
          saved.activeControlPort && saved.activeWebPort ?
            tr('当前端口　投屏 ', 'Active ports　Casting ') + saved.activeControlPort + tr(' · 指引 ', ' · Guide ') + saved.activeWebPort :
            tr('当前状态　接收已关闭', 'No active ports · Receiving is off');
        const interval = value('wallpaperInterval');
        id('wallpaperInterval').max = interval === saved?.wallpaperInterval && interval > 300 ? String(interval) : '300';
        id('wallpaperInterval').setCustomValidity(interval !== 0 && interval < 5 ?
          tr('请输入 0 或 5 至 300。', 'Enter 0 or a value from 5 to 300.') : '');
        id('clearWifiRow').hidden = !saved?.hasWifiPassword;
        id('wifiPassword').disabled = value('clearWifi');
        id('wifiPassword').placeholder = saved?.hasWifiPassword ? tr('已设置，留空保留', 'Set, leave blank to keep') : tr('留空不显示', 'Leave blank to hide');
        const hasPin = saved?.requiresPin;
        id('pin').placeholder = hasPin ? tr('已设置', 'Set') : tr('未设置', 'Not set');
        id('clearRow').hidden = !hasPin;
        id('pin').disabled = value('clear');
        const restricted = value('dynamicPin') || (!value('clear') && (hasPin || !!id('pin').value));
        id('restricted').hidden = !restricted;
        preview(restricted);
        const dirty = Object.keys(patch()).length !== 0;
        id('debugStatus').textContent = tr(...debugMessages[debugState]);
        id('debugStatus').classList.toggle('warn', debugState === 'failed');
        id('controls').disabled = !online || saving || mediaBusy;
        id('retry').hidden = online !== false;
        id('reset').disabled = !dirty || saving || mediaBusy;
        id('save').disabled = !dirty || saving || !online || mediaBusy;
        const key = online === false ? 'offline' : message || (dirty ? 'dirty' : '');
        id('result').textContent = key ? tr(...messages[key]) : tr('就绪', 'Ready');
        id('result').classList.toggle('warn', key === 'offline' || key === 'failed' || key === 'invalid');
      }
      // Fetch thumbnails with a bearer header. Never expose credentials in
      // resource URLs or send local file names in requests.
      const images = new Map();
      let mediaBusy = false, mediaGeneration = 0, mediaSignature = '', currentPoster = null;
      function discardImages() {
        mediaGeneration++;
        mediaSignature = '';
        for (const url of images.values())
          URL.revokeObjectURL(url);
        images.clear();
        for (const key of ['previewLogo', 'logoPreview', 'previewBackdrop', 'qrImage']) {
          id(key).removeAttribute('src');
          id(key).hidden = true;
        }
        id('wallpaperList').replaceChildren();
        id('logoEmpty').hidden = false;
      }
      window.addEventListener('pagehide', discardImages);
      function imageURL(key, image) {
        const src = images.get(key);
        if (src) {
          if (image.src !== src)
            image.src = src;
        }
        else
          image.removeAttribute('src');
        image.hidden = !src;
      }
      // Match StandbyCanvas luminance sampling on the local thumbnail.
      id('previewBackdrop').onload = event => {
        const surface = document.createElement('canvas');
        surface.width = surface.height = 24;
        const context = surface.getContext('2d');
        context.imageSmoothingEnabled = false;
        context.drawImage(event.target, -36, 0, 60, 24);
        const bytes = context.getImageData(0,0,24,24).data;
        let sum = 0;
        for (let i=0; i<bytes.length; i+=4)
          sum += (0.2126 * bytes[i] + 0.7152 * bytes[i+1] + 0.0722 * bytes[i+2]) * bytes[i+3]/255;
        event.target.dataset.light = String(sum/(24*24*255) >= 0.58);
        preview(!id('restricted').hidden);
      };
      function showPoster(key) {
        currentPoster = key;
        imageURL(key, id('previewBackdrop'));
        preview(id('restricted').hidden === false);
      }
      function wallpaperRows() {
        const list = id('wallpaperList'), uploaded = saved?.wallpaperIDs || [];
        const items = uploaded.length ? uploaded : saved?.stockIDs || [];
        list.replaceChildren();
        items.forEach((key, i) => {
          const row = document.createElement('li');
          row.className = 'wallpaper-item';
          row.dataset.id = key;
          const info = document.createElement('button');
          info.className = 'wallpaper-info btn btn-ghost';
          info.type = 'button';
          const thumb = document.createElement('img');
          thumb.className = 'wallpaper-thumb';
          thumb.alt = '';
          imageURL(key, thumb);
          const stockNames = {
            'alpine.jpg': tr('晨雾山湖', 'Alpine dawn'), 'coast.jpg': tr('蓝调海岸', 'Blue coast'),
            'dunes.jpg': tr('暖金沙丘', 'Golden dunes')
          };
          info.append(thumb, stockNames[key] || tr('壁纸 ', 'Wallpaper ') + (i + 1));
          info.onclick = () => { showPoster(key); showPreview(true); };
          if (!uploaded.length) {
            row.append(info, tr('内置', 'Built in'));
            list.append(row);
            return;
          }
          const actions = document.createElement('div');
          actions.className = 'btn-row';
          function action(kind, text, callback, disabled = false) {
            const button = document.createElement('button');
            button.type = 'button';
            button.className = 'btn btn-ghost';
            button.dataset.action = kind;
            button.textContent = text;
            button.disabled = disabled;
            button.onclick = callback;
            actions.append(button);
          }
          const move = offset => {
            const ids = [...items];
            [ids[i], ids[i + offset]] = [ids[i + offset], ids[i]];
            modifyMedia('wallpapers', () => api('media/wallpapers/order', { ids }));
          };
          action('up', tr('上移', 'Up'), () => move(-1), i === 0);
          action('down', tr('下移', 'Down'), () => move(1), i === items.length - 1);
          action('delete', tr('删除', 'Delete'), () => removeMedia('wallpapers', key));
          row.append(info, actions);
          list.append(row);
        });
      }
      function syncLibrary() {
        const slides = saved.wallpaperIDs.length ? saved.wallpaperIDs : saved.stockIDs || [];
        const keys = [...slides];
        const qr = saved.guideURL ? 'qr' : null;
        if (saved.logoID)
          keys.unshift(saved.logoID);
        if (qr)
          keys.unshift(qr);
        const signature = JSON.stringify([saved.guideURL, saved.logoID, keys]);
        if (mediaSignature === signature)
          return;
        if (saved.guideURL !== id('qrImage').dataset.guide) {
          if (images.has('qr'))
            URL.revokeObjectURL(images.get('qr'));
          images.delete('qr');
          id('qrImage').dataset.guide = saved.guideURL || '';
        }
        mediaSignature = signature;
        const generation = ++mediaGeneration;
        for (const [key, url] of images)
          if (!keys.includes(key)) {
            URL.revokeObjectURL(url);
            images.delete(key);
          }
        function paint() {
          imageURL(saved.logoID, id('previewLogo'));
          imageURL(saved.logoID, id('logoPreview'));
          imageURL(qr, id('qrImage'));
          id('logoEmpty').hidden = !!saved.logoID;
          id('deleteLogo').disabled = !saved.logoID;
          wallpaperRows();
          showPoster(slides[0] || null);
        }
        paint();
        const missing = keys.filter(key => !images.has(key));
        async function worker() {
          while (generation === mediaGeneration && missing.length) {
            const key = missing.shift();
            try {
              const src = key === 'qr' ? 'qr' : 'thumbnail/' + encodeURIComponent(key);
              const response = await fetch('/api/v1/media/' + src, { cache: 'no-store', redirect: 'error', signal: AbortSignal.timeout(6000),
                headers: { Authorization: 'Bearer ' + token } });
              if (!response.ok || !response.headers.get('Content-Type')?.startsWith('image/png'))
                throw Error();
              const blob = await response.blob();
              if (generation !== mediaGeneration)
                return;
              images.set(key, URL.createObjectURL(blob));
            }
            catch {
              if (generation === mediaGeneration)
                mediaSignature = '';
            }
          }
        }
        Promise.all([worker(), worker(), worker()]).then(() => { if (generation === mediaGeneration)
          paint(); });
      }
      async function modifyMedia(kind, operation) {
        if (!online || mediaBusy || saving)
          return;
        const status = id(kind === 'logo' ? 'logoStatus' : 'wallpaperStatus');
        mediaBusy = true;
        status.classList.remove('warn');
        status.textContent = tr('正在处理…', 'Working…');
        render();
        try {
          const data = await operation();
          saved = { ...saved, logoID: data.logoID, wallpaperIDs: data.wallpaperIDs };
          syncLibrary();
          status.textContent = tr('已更新', 'Updated');
        }
        catch {
          status.classList.add('warn');
          status.textContent = tr('未能完成操作，请检查图片格式、大小和连接后重试。', 'Could not finish. Check the image format, size and connection, then retry.');
          if (!statusPending)
            await refresh();
        }
        finally {
          mediaBusy = false;
          render();
        }
      }
      function removeMedia(kind, key) {
        const isLogo = kind === 'logo';
        if (!confirm(isLogo ? tr('删除本机配置的 Logo？', 'Delete the logo from this Mac?') : tr('从图库删除这张壁纸？', 'Remove this wallpaper from the library?')))
          return;
        modifyMedia(kind, () => api('media/' + kind + (isLogo ? '' : '/' + encodeURIComponent(key)), null, 'DELETE'));
      }
      function choose(kind, input) {
        const files = [...input.files];
        input.value = '';
        if (!files.length)
          return;
        const isLogo = kind === 'logo';
        if (isLogo && saved.logoID && !confirm(tr('替换现有 Logo？', 'Replace the current logo?')))
          return;
        const status = id(isLogo ? 'logoStatus' : 'wallpaperStatus');
        if (files.some(f => !f.size || f.size > 24 * 1024 * 1024) || (!isLogo && saved.wallpaperIDs.length + files.length > 50)) {
          status.textContent = tr('每张图片上限 24 MiB，图库最多保存 50 张。', '24 MiB per image, up to 50 wallpapers.');
          status.classList.add('warn');
          return;
        }
        modifyMedia(kind, async () => {
          let result;
          for (const [i, file] of files.entries()) {
            status.textContent = tr('上传中 ', 'Uploading ') + (i + 1) + ' / ' + files.length;
            result = await api('media/' + kind, file);
          }
          return result;
        });
      }
      id('uploadLogo').onclick = () => id('logoFile').click();
      id('logoFile').onchange = e => choose('logo', e.target);
      id('deleteLogo').onclick = () => removeMedia('logo');
      id('addWallpaper').onclick = () => id('wallpaperFiles').click();
      id('wallpaperFiles').onchange = e => choose('wallpapers', e.target);
      async function api(path, patch = {}, method = 'POST') {
        if (!token)
          throw Error();
        const binary = patch instanceof Blob;
        const res = await fetch('/api/v1/' + path, { method, cache: 'no-store', redirect: 'error',
          signal: AbortSignal.timeout(binary ? 30000 : 6000), headers: { Authorization: 'Bearer ' + token, 'Content-Type': binary ? 'application/octet-stream' : 'application/json' },
          body: binary ? patch : patch == null ? null : JSON.stringify(patch) });
        if (!res.ok)
          throw Error(res.status);
        return res.json();
      }
      id('privacyStop').onclick = async () => {
        try {
          await api('stop');
          clearSecret();
          discardImages();
          online = false;
          document.body.textContent = tr('已关闭接收服务和本机设置。', 'Receiver and local settings closed.');
        }
        catch {
          online = false;
          render();
        }
      };
      async function refresh() {
        if (statusPending || saving)
          return;
        statusPending = true;
        const previous = saved;
        try {
          const data = formData(await api('status'));
          if (saving || previous !== saved)
            return;
          online = true;
          // A desktop shortcut can change this switch outside the page.
          // Keep the persisted value and checkbox in sync even with drafts.
          if (saved && saved.debug !== data.debug) {
            saved.debug = data.debug;
            id('debug').checked = data.debug;
            debugState = 'idle';
          }
          if (!saved || !Object.keys(patch()).length) {
            saved = data;
            restore();
            syncLibrary();
          }
          else {
            syncDisplay(data);
            for (const key of ['enabled', 'busy', 'activeControlPort', 'activeWebPort', 'logoID', 'wallpaperIDs', 'stockIDs', 'quickCode', 'guideURL'])
              saved[key] = data[key];
            render();
            syncLibrary();
          }
        }
        catch {
          if (!saving && previous === saved) {
            online = false;
            render();
          }
        }
        finally {
          statusPending = false;
        }
      }
      // The overlay is a live switch. Never commit other edits, especially
      // pending PIN, network-access or guest Wi-Fi changes, in this request.
      id('debug').onchange = async () => {
        if (!saved || !online || saving || mediaBusy)
          return;
        const wanted = value('debug');
        saving = true;
        debugState = 'sending';
        render();
        try {
          const data = formData(await api('config', { debug: wanted }));
          syncDisplay(data);
          saved = { ...saved, debug: data.debug };
          id('debug').checked = data.debug;
          debugState = data.debug !== wanted ? 'failed' : data.debug ? 'enabled' : 'disabled';
        } catch (error) {
          id('debug').checked = saved.debug;
          debugState = 'failed';
          online = error.message === '400';
        } finally {
          saving = false;
          render();
        }
      };
      id('prefs').oninput = event => {
        if (event.target.id === 'animate')
          id('wallpaperMotion').value = event.target.checked ? 'both' : 'none';
        if (value('clearWifi'))
          id('wifiPassword').value = '';
        if (value('clear'))
          id('pin').value = '';
        message = '';
        render();
      };
      id('prefs').onsubmit = async (event) => {
        event.preventDefault();
        if (id('save').disabled)
          return;
        const changes = patch();
        const sensitive = ['controlPort', 'webPort', 'showWifiHint', 'wifiSsid', 'wifiPassword', 'pin', 'diagnostics', 'dynamicPin', 'airPlay', 'dlna', 'policy'];
        const interrupt = saved.busy && ['name', 'customBroadcastName', 'airPlay', 'dlna', 'dynamicPin', 'pin'].some(key => key in changes);
        if ((interrupt || sensitive.some(key => key in changes)) && !confirm(interrupt ?
          tr('更改可能会中断当前投屏。继续保存？', 'These changes may interrupt casting. Continue?') :
          tr('确认修改接收、网络权限或访客 Wi-Fi 展示设置？', 'Apply casting, network access or guest Wi-Fi display changes?')))
          return;
        saving = true;
        message = 'saving';
        render();
        try {
          // Legacy presentation-only requests reset the display mode. Keep any
          // new desktop selection made since the last page refresh.
          if ('presentation' in changes) {
            changes.displayMode ??= (await api('status')).displayMode;
            if (changes.presentation === 'silent' && changes.displayMode === 'fullscreen')
              changes.presentation = 'fullscreen';
          }
          saved = formData(await api('config', changes));
          online = true;
          message = 'saved';
          restore();
          syncLibrary();
        }
        catch (error) {
          online = error.message === '400';
          message = 'failed';
        }
        finally {
          saving = false;
          render();
        }
      };
      id('reset').onclick = () => { message = ''; restore(); };
      id('retry').onclick = refresh;
      window.addEventListener('focus', () => {
        if (online && !mediaBusy) refresh();
      });
      translate();
      refresh();
      setInterval(() => { if (!document.hidden && online && !mediaBusy)
        refresh(); }, 15000);
    })();
    """#
}
