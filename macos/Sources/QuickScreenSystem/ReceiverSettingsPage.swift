extension MacReceiver {
    static let page = #"""
    <!doctype html>
    <html lang="zh-CN" data-theme="dark"><head>
    <meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
    <meta name="referrer" content="no-referrer">
    <title>QuickScreen 大屏配置台</title><style>\#(receiverStyle)</style>
    </head><body>
    <header class="topbar">
      <div class="topbar-main">
        <div class="topbar-identity">
          <div class="room-heading"><span id="roomHeading">QuickScreen Mac</span><span data-en="Receiver settings">接收设置</span></div>
          <div class="meta-line">
            <span id="connection" class="pill pill-warn" role="status"></span>
            <span id="codeBadge" class="code-badge"></span>
            <span id="activity" class="muted"></span>
          </div>
        </div>
        <div class="tools">
          <button type="button" class="btn btn-danger" id="privacyStop" hidden data-en="Stop receiver">停止接收服务</button>
          <select id="language" aria-label="Language · 语言"><option value="zh-CN">简体中文</option><option value="en">English</option></select>
          <select id="theme" aria-label="Appearance · 外观"><option value="dark" data-en="Dark">深色</option><option value="light" data-en="Light">浅色</option><option value="system" data-en="System">跟随系统</option></select>
        </div>
      </div>
      <div class="status-strip">
        <output id="result" class="save-status muted" role="status"></output>
        <button type="button" class="btn btn-ghost btn-xs" id="retry" hidden data-en="Retry">重试</button>
        <button type="button" class="btn btn-ghost btn-xs" id="previewToggle" aria-controls="previewArea" data-en="Preview">预览</button>
        <button type="button" class="btn btn-ghost btn-xs" id="reset" disabled data-en="Revert">撤销修改</button>
        <button type="submit" form="prefs" class="btn btn-primary btn-xs" id="save" disabled data-en="Save">保存设置</button>
      </div>
      <nav class="tabs" role="tablist" aria-label="QuickScreen">
        <button id="tab-btn-brand" class="tab" role="tab" aria-selected="true" aria-controls="tab-brand" data-en="Brand">品牌展示</button>
        <button id="tab-btn-layout" class="tab" role="tab" aria-selected="false" aria-controls="tab-layout" data-en="Layout">布局图库</button>
        <button id="tab-btn-security" class="tab" role="tab" aria-selected="false" aria-controls="tab-security" data-en="Security">投屏安全</button>
        <button id="tab-btn-system" class="tab" role="tab" aria-selected="false" aria-controls="tab-system" data-en="System">系统运维</button>
      </nav>
    </header>
    <div class="workspace">
      <aside class="preview-area" id="previewArea">
        <div id="preview">
          <img id="previewBackdrop" alt="" hidden>
          <div id="instructions">
            <strong data-en="Quick guide">快速投屏指引</strong>
            <h3 id="previewTitle"></h3>
            <div class="step"><b id="guideKind"></b><strong id="guideAction"></strong><small id="guideTip"></small></div>
            <div class="step"><b id="secondKind"></b><strong id="secondAction"></strong><small id="secondTip"></small></div>
            <div class="step" id="manual"><b data-en="Manual connection">手动定位连接</b><strong id="guideCode"></strong></div>
            <small id="shortcut" data-en="Press ⌘K to open playback controls.">按 ⌘K 或右键选择「播放控制」可随时打开控制面板</small>
          </div>
          <div id="panel">
            <img id="previewLogo" alt="" hidden>
            <strong id="previewCompany"></strong>
            <b id="previewTime"></b><span id="previewDate"></span>
            <span id="previewName"></span><span id="previewWifi"></span>
            <b id="previewCode"></b><span id="previewNotice"></span>
            <span id="previewNetwork"></span>
          </div>
          <div id="previewQR" hidden><img id="qrImage" alt=""><span id="qrText" data-en="Scan for casting instructions">扫码查看投屏指引</span></div>
        </div>
        <p class="muted" data-en="Live layout preview. Private fields are masked. Save to apply the layout on this Mac.">待机布局实时预览，敏感信息已隐藏。保存后在本机生效。</p>
        <p class="muted" id="presentationHint" data-en="Choose Always show standby to display this layout between casts.">在「布局图库」中选择「常驻展示」，即可在空闲时显示此布局。</p>
      </aside>
      <main class="content">
        <form id="prefs" method="post" autocomplete="off"><fieldset id="controls" disabled>
          <section id="tab-brand" class="tab-panel" role="tabpanel" aria-labelledby="tab-btn-brand" tabindex="0">
            <div class="card">
              <h3 data-en="Room and discovery names">房间名称与投屏发现名</h3>
              <label class="field"><span data-en="Room name (used by AirPlay and QuickScreen)">当前房间名称（同步 AirPlay 与 QuickScreen 发现名）</span>
                <input type="text" id="name" name="name" maxlength="48" required spellcheck="false"></label>
              <p class="muted"><span data-en="Active discovery name">当前生效投屏名称</span>　<strong id="resolvedName"></strong></p>
              <details class="advanced"><summary data-en="Advanced discovery settings">高级广播设置</summary>
                <label class="field"><span data-en="Custom discovery name (leave blank to use the room name)">自定义投屏发现名（留空则自动跟随房间名）</span>
                  <input type="text" id="customBroadcastName" maxlength="48" spellcheck="false"></label>
              </details>
              <div data-slider="roomFontSizeSp" data-unit="sp" data-range="16 48 22" data-en="Room name size">房间名称字号</div>
            </div>
            <div class="card">
              <h3 data-en="Company or organization logo">公司 / 组织 Logo</h3>
              <div class="logo-row">
                <div class="logo-preview-box"><img id="logoPreview" hidden alt="Logo"><span class="muted" id="logoEmpty" data-en="No logo">未上传 Logo</span></div>
                <div class="logo-actions">
                  <button id="uploadLogo" class="btn btn-primary" type="button" data-en="Upload logo">上传 Logo</button>
                  <input id="logoFile" type="file" accept="image/png,image/jpeg,image/webp,image/heic,image/heif,.heic,.heif" hidden>
                  <button id="deleteLogo" class="btn btn-ghost" type="button" disabled data-en="Delete">删除</button>
                </div>
              </div>
              <label class="switch-row"><span data-en="Show company logo">显示公司 Logo</span><input id="logoVisible" type="checkbox"></label>
              <div data-slider="logoHeightDp" data-unit="dp" data-range="24 160 56" data-en="Logo height">Logo 显示高度</div>
              <p class="muted" data-en="PNG, JPEG, WebP or HEIC/HEIF up to 24 MiB. Uploads take effect immediately.">支持 PNG、JPEG、WebP 和 HEIC / HEIF，最多 24 MiB。上传后立即生效。</p>
              <p id="logoStatus" class="muted" role="status"></p>
            </div>
            <div class="card">
              <h3 data-en="Brand title and alignment">品牌标题与排版对齐</h3>
              <label class="field"><span data-en="Company or organization name">公司 / 组织名称</span><input id="companyName" type="text" maxlength="120"></label>
              <div data-slider="titleFontSizeSp" data-unit="sp" data-range="18 64 32" data-en="Company name size">公司名称字号</div>
              <div class="field"><span id="alignLabel" data-en="Information panel alignment">右侧信息区内容对齐</span>
                <input type="hidden" id="infoAlign" value="left">
                <div class="segmented" data-group="infoAlign" role="radiogroup" aria-labelledby="alignLabel">
                  <button type="button" data-value="left" role="radio" class="seg-btn" data-en="Left">居左对齐</button>
                  <button type="button" data-value="center" role="radio" class="seg-btn" data-en="Center">居中对齐</button>
                </div>
              </div>
            </div>
            <div class="card" id="panelControls">
              <h3 data-en="Panel width, margins and opacity">右侧显示区域尺寸、边距与透明度</h3>
              <div data-slider="panelWidthPct" data-unit="%" data-range="24 58 38" data-en="Panel width">右侧区域宽度</div>
              <div data-slider="panelBgOpacityPct" data-unit="%" data-range="0 100 78" data-en="Background opacity (0% transparent – 100% solid)">背景不透明度（0% 全透明 — 100% 纯色）</div>
              <div class="two-col">
                <div data-slider="panelMarginTopDp" data-unit="dp" data-range="0 96 32" data-en="Top margin">上距离（距屏幕上沿）</div>
                <div data-slider="panelMarginBottomDp" data-unit="dp" data-range="0 96 32" data-en="Bottom margin">下距离（距屏幕下沿）</div>
                <div data-slider="panelMarginLeftDp" data-unit="dp" data-range="0 96 24" data-en="Left spacing">左距离（左侧间距）</div>
                <div data-slider="panelMarginRightDp" data-unit="dp" data-range="0 96 32" data-en="Right margin">右距离（距屏幕右沿）</div>
              </div>
              <button type="button" class="btn btn-ghost full" id="resetPanel" data-en="Restore default panel size and opacity">恢复默认区域尺寸与透明度</button>
            </div>
            <div class="card">
              <h3 data-en="Lower-left QR code style">左下角配置二维码样式</h3>
              <label class="switch-row"><span data-en="Show casting instructions QR code">显示左下角投屏指引二维码</span><input id="showQR" type="checkbox"></label>
              <div class="field"><span id="qrLabel" data-en="QR code format">二维码展示形式</span>
                <input type="checkbox" id="qrShowText" hidden>
                <div class="segmented" data-group="qrShowText" role="radiogroup" aria-labelledby="qrLabel">
                  <button type="button" data-value="true" role="radio" class="seg-btn" data-en="Code and caption">二维码 + 文字说明</button>
                  <button type="button" data-value="false" role="radio" class="seg-btn" data-en="Code only">仅显示二维码</button>
                </div>
              </div>
              <div data-slider="qrSizeDp" data-unit="dp" data-range="24 180 30" data-en="QR code size">二维码大小</div>
            </div>
            <div class="card">
              <h3 data-en="Clock, date and instructions">时钟、日期与引导信息</h3>
              <label class="switch-row"><span data-en="Show clock">显示时钟</span><input id="standbyClock" type="checkbox"></label>
              <label class="switch-row"><span data-en="24-hour clock">24 小时制时钟</span><input id="clock24h" type="checkbox"></label>
              <div data-slider="timeFontSizeSp" data-unit="sp" data-range="32 96 54" data-en="Time size">时间字体大小</div>
              <label class="switch-row"><span data-en="Show date and weekday">显示日期与星期</span><input id="standbyDate" type="checkbox"></label>
              <div data-slider="dateFontSizeSp" data-unit="sp" data-range="12 32 16" data-en="Date size">日期字体大小</div>
              <label class="switch-row"><span data-en="Show guest Wi-Fi details">显示访客 Wi-Fi 提示</span><input id="showWifiHint" type="checkbox"></label>
              <div class="two-col">
                <label class="field"><span data-en="Wi-Fi network (SSID)">Wi-Fi 名称 (SSID)</span><input id="wifiSsid" type="text" maxlength="64"></label>
                <label class="field"><span data-en="Guest password (optional)">访客密码（可选）</span><input id="wifiPassword" type="password" autocomplete="new-password" maxlength="64"></label>
              </div>
              <label class="switch-row" id="clearWifiRow"><span data-en="Remove stored guest password">清除已保存的访客密码</span><input id="clearWifi" type="checkbox"></label>
              <p class="muted" data-en="Enabling the hint displays the network and guest password publicly on standby.">开启提示后，网络名称及访客密码将公开显示在待机画面。</p>
              <label class="switch-row"><span data-en="Show Quick Connect code">显示 6 位快连码</span><input id="showQuickCode" type="checkbox"></label>
              <label class="switch-row"><span data-en="Show casting instructions">显示投屏指引</span><input id="standbyGuide" type="checkbox"></label>
              <label class="field"><span data-en="Welcome message">底部欢迎语 / 投屏短句</span><textarea id="welcomeNotice" rows="2" maxlength="240"></textarea></label>
            </div>
          </section>
          <section id="tab-layout" class="tab-panel" role="tabpanel" aria-labelledby="tab-btn-layout" tabindex="0" hidden>
            <div class="card">
              <h3 id="layoutTitle" data-en="Standby layout">待机布局模板</h3>
              <input type="hidden" id="template" value="minimal">
              <div class="layout-grid" data-group="template" role="radiogroup" aria-labelledby="layoutTitle">
                <button type="button" class="layout-card" role="radio" data-value="classic">
                  <div class="thumb thumb-split"><span></span><span></span></div>
                  <strong data-en="Classic split">经典左右分栏</strong><small data-en="Slideshow on the left, branding and time on the right">左侧 60% 海报轮播，右侧品牌与时间</small>
                </button>
                <button type="button" class="layout-card" role="radio" data-value="minimal">
                  <div class="thumb thumb-immersive"><span></span></div>
                  <strong data-en="Immersive wallpaper">全屏沉浸壁纸</strong><small data-en="Full 16:9 wallpaper with a floating information card">16:9 满屏海报叠加右侧磨砂卡片</small>
                </button>
                <button type="button" class="layout-card" role="radio" data-value="meeting">
                  <div class="thumb thumb-guide"><span></span><span></span></div>
                  <strong data-en="Meeting room guide">会议室投屏指引</strong><small data-en="Instructions for iOS AirPlay and Mac">内置 iOS AirPlay 与 Mac 无线投屏步骤指南</small>
                </button>
              </div>
              <div class="field"><span id="cardThemeLabel" data-en="Information card theme">信息卡片主题</span>
                <input id="cardTheme" type="hidden" value="dark">
                <div class="segmented" data-group="cardTheme" role="radiogroup" aria-labelledby="cardThemeLabel">
                  <button type="button" data-value="dark" role="radio" class="seg-btn" data-en="Frosted dark">深色毛玻璃</button>
                  <button type="button" data-value="light" role="radio" class="seg-btn" data-en="Frosted light">浅色毛玻璃</button>
                  <button type="button" data-value="auto" role="radio" class="seg-btn" data-en="Auto brightness">亮度自动适配</button>
                </div>
              </div>
              <label class="field"><span data-en="Standby screen">待机画面</span>
                <select id="presentation"><option value="silent" data-en="Silent standby">静默等待</option><option value="standby" data-en="Always show standby">常驻展示</option></select>
              </label>
              <label class="field"><span data-en="Output display">目标显示器</span>
                <select id="outputScreen"><option value="auto" data-en="Follow receiver window">自动跟随接收窗口</option><option value="primary" data-en="System primary display">系统主显示器</option></select>
              </label>
              <label class="field"><span data-en="Default display mode">默认显示方式</span>
                <select id="displayMode"><option value="window" data-en="Window">窗口</option><option value="fullscreen" data-en="Full screen">全屏</option><option value="pip" data-en="Picture in Picture">画中画</option></select>
              </label>
            </div>
            <div class="card">
              <div class="row-between wrap-row">
                <h3 data-en="Wallpaper library">背景图库</h3>
                <button type="button" class="btn btn-primary btn-sm" id="addWallpaper" data-en="Add wallpaper">添加壁纸</button>
                <input id="wallpaperFiles" type="file" accept="image/png,image/jpeg,image/webp,image/heic,image/heif,.heic,.heif" hidden multiple>
              </div>
              <p class="muted" id="wallpaperStatus" role="status"></p>
              <div class="two-col">
                <label class="field"><span data-en="Image fit">画面填充模式</span>
                  <select id="fitMode"><option value="cover" data-en="Cover">铺满裁切 (Cover)</option><option value="contain" data-en="Contain">完整适应 (Contain)</option></select>
                </label>
                <label class="field"><span data-en="Interval (seconds, 0 keeps the first image)">轮播间隔（秒，0 为固定首图）</span>
                  <input type="number" required id="wallpaperInterval" min="0" max="300"></label>
              </div>
              <label class="switch-row"><span data-en="Animate wallpapers with pans and gentle zooms">背景灵动动效（高图上下移动 · 宽图左右移动 · 同比例呼吸缩放）</span><input type="checkbox" id="animate"></label>
              <label class="field"><span data-en="Motion">壁纸动态效果</span>
                <select id="wallpaperMotion"><option value="none" data-en="Still">静态</option><option value="pan" data-en="Pan">平移</option><option value="breathe" data-en="Gentle zoom">呼吸</option><option value="both" data-en="Pan and zoom">平移和呼吸</option></select>
              </label>
              <label class="switch-row"><span data-en="4K decoding and rendering when supported. For best results use 3840×2160 images.">待机 4K 解码与渲染（根据输出分辨率和设备能力自动适配，建议上传 3840×2160 原图）</span><input id="wallpaper4K" type="checkbox"></label>
              <label class="switch-row"><span data-en="Use HDR wallpaper when supported">HDR 壁纸（按设备能力自动适配）</span><input id="wallpaperHDR" type="checkbox"></label>
              <p class="muted" data-en="JPEG, PNG, WebP and HEIC/HEIF up to 24 MiB each. Media changes take effect immediately on this Mac.">支持 JPEG、PNG、WebP 和 HEIC / HEIF，每张最多 24 MiB。素材变更在本机立即生效。</p>
              <p class="muted" data-en="Immersive mode uses three built-in landscapes when no uploaded or local wallpaper is selected.">全屏沉浸壁纸模式下，未上传或选择本机壁纸时使用内置的晨雾山湖、蓝调海岸和暖金沙丘。</p>
              <ul id="wallpaperList" class="wallpaper-list"></ul>
            </div>
          </section>
          <section id="tab-security" class="tab-panel" role="tabpanel" aria-labelledby="tab-btn-security" tabindex="0" hidden>
            <div class="card">
              <h3 data-en="PIN and concurrent casting">防误投 PIN 与多人并发策略</h3>
              <label class="switch-row"><span data-en="Generate a dynamic PIN">每次动态刷新投屏 PIN</span><input id="dynamicPin" type="checkbox"></label>
              <p class="muted" data-en="Dynamic PIN takes priority. Leave blank to keep your fixed PIN.">动态 PIN 优先于固定 PIN。下方留空可保留原有固定 PIN。</p>
              <label class="field"><span data-en="Fixed PIN (4 digits)">固定 PIN 码（仅限 4 位数字）</span><input id="pin" name="pin" type="password" inputmode="numeric" pattern="[0-9]{4}" maxlength="4" autocomplete="new-password"></label>
              <label id="clearRow" class="switch-row"><span data-en="Remove fixed PIN">清除固定 PIN</span><input id="clear" type="checkbox"></label>
              <label class="switch-row"><span data-en="Allow computers to run LAN diagnostics before casting">允许电脑在投屏前进行完整检测</span><input type="checkbox" id="diagnostics"></label>
              <p class="muted" data-en="Use on trusted networks only. Each test lasts up to 20 seconds.">仅在可信网络中开启。每次检测最长 20 秒。</p>
              <div class="field"><span id="policyLabel" data-en="When already casting">多人投屏并发策略</span>
                <input type="hidden" id="policy" value="last">
                <div class="segmented" data-group="policy" role="radiogroup" aria-labelledby="policyLabel">
                  <button type="button" data-value="last" role="radio" class="seg-btn" data-en="Allow takeover">后投直接抢占</button>
                  <button type="button" data-value="lock" role="radio" class="seg-btn" data-en="Keep current cast">先到先得锁定</button>
                </div>
              </div>
            </div>
            <div class="card">
              <h3 data-en="Casting protocols">接收协议</h3>
              <label class="switch-row">AirPlay<input type="checkbox" id="airPlay"></label>
              <label class="field"><span data-en="AirPlay mirroring resolution">AirPlay 镜像分辨率</span>
                <select id="airPlayResolution">
                  <option value="auto" data-en="Match display (up to 4K)">自动匹配显示器（最高 4K）</option>
                  <option value="1080p" data-en="1080p · Low latency">1080p · 低延迟</option>
                  <option value="2k" data-en="2K · Balanced">2K · 均衡（1440p）</option>
                  <option value="4k" data-en="4K · High detail">4K · 高清</option>
                  <option value="5k" data-en="5K · Experimental">5K · 实验性</option>
                </select>
              </label>
              <label class="field"><span data-en="Maximum frame rate">镜像最高帧率</span>
                <select id="airPlayFPS">
                  <option value="auto" data-en="Automatic">自动</option>
                  <option value="30">30 fps</option><option value="60">60 fps</option>
                </select>
              </label>
              <p class="muted" data-en="Reconnect to apply. Automatic mode requests up to 4K at 60 fps. At 5K, automatic frame rate is capped at 30 fps. The sender chooses the codec and actual frame rate. If 5K H.264 stutters, try 4K or use QuickScreen Direct for 5K. Video streaming is unaffected.">保存后重新连接镜像生效。自动模式最高 4K 60 fps。选择 5K 时，自动帧率上限为 30 fps。实际编码和帧率由发送端决定。如果 5K H.264 卡顿，建议改用 4K，或用 QuickScreen Direct 投送 5K。视频直投不受影响。</p>
              <label class="switch-row">DLNA<input type="checkbox" id="dlna"></label>
              <p class="muted warn" id="restricted" data-en="A PIN restricts casting to QuickScreen Direct. AirPlay and DLNA resume according to these preferences when PIN protection is off.">启用 PIN 后仅允许 QuickScreen Direct 投屏。解除 PIN 后将按以上偏好恢复 AirPlay 和 DLNA。</p>
            </div>
            <div class="card">
              <h3 data-en="Web access">网页管理安全</h3>
              <p class="muted" data-en="Local access only. This management link expires in 10 minutes. Reopen settings in QuickScreen to reconnect.">仅允许本机管理。本机管理链接十分钟后失效。请从 QuickScreen 重新打开设置以恢复连接。</p>
            </div>
          </section>
          <section id="tab-system" class="tab-panel" role="tabpanel" aria-labelledby="tab-btn-system" tabindex="0" hidden>
            <div class="card">
              <h3 data-en="Mac receiver">Mac 接收服务</h3>
              <p class="muted" data-en="Start receiving in QuickScreen on this Mac. Receiving is off each time the app opens.">请在这台 Mac 的 QuickScreen 中开启接收。每次启动应用时，接收默认关闭。</p>
              <label class="field"><span data-en="Picture size">画面比例</span>
                <select id="aspect"><option value="fit" data-en="Fit">完整显示</option><option value="fill" data-en="Fill &amp; crop">裁切填满</option><option value="stretch" data-en="Stretch">拉伸</option></select>
              </label>
              <div data-slider="loadingScalePct" data-unit="%" data-range="40 120 50" data-en="Video loading indicator size">视频加载条大小</div>
              <label class="switch-row"><span data-en="Allow connected Direct senders to select the output display for this session">允许已连接的发送端选择本次投屏的目标显示器</span><input type="checkbox" id="allowDisplaySelection"></label>
              <label class="switch-row"><span data-en="Always on top">窗口置顶</span><input type="checkbox" id="alwaysOnTop"></label>
              <label class="switch-row"><span data-en="Also keep windowed and picture-in-picture displays awake (always on in fullscreen)">窗口和画中画也保持常亮（全屏始终常亮）</span><input id="keepScreenOn" type="checkbox"></label>
              <p class="muted" data-en="Silent standby allows normal sleep. System locking still applies.">静默等待不阻止休眠，常亮不影响系统锁屏。</p>
              <label class="switch-row"><span data-en="OLED pixel shift (60 seconds)">OLED 像素微移防烧屏 (60s)</span><input id="oledPixelShift" type="checkbox"></label>
              <label class="switch-row"><span data-en="Show debug overlay">显示调试信息</span><input id="debug" type="checkbox" aria-describedby="debugStatus"></label>
              <p class="muted" id="debugStatus" role="status"></p>
            </div>
            <div class="card">
              <h3 data-en="Local network ports">局域网服务端口</h3>
              <div class="two-col">
                <label class="field"><span data-en="Direct casting port">Direct 投屏控制端口</span>
                  <input id="controlPort" type="number" inputmode="numeric" required min="1024" max="65535"></label>
                <label class="field"><span data-en="Guide and discovery port">投屏指引与设备发现端口</span>
                  <input id="webPort" type="number" inputmode="numeric" required min="1024" max="65535"></label>
              </div>
              <p class="mono muted" id="activePorts"></p>
              <p class="muted" data-en="Choose two different ports from 1024 to 65535. Defaults are 9870 and 9980. If occupied, default ports change automatically. Custom ports may affect Quick Connect. Changes take effect next time you start the receiver manually. Web settings remain local.">请使用两个不同的端口，范围 1024–65535。默认 9870 和 9980，默认端口冲突时自动换用其他端口。修改端口可能影响快连码，下次手动开启接收后生效。本机管理页面不使用这两个端口。</p>
            </div>
            <div class="card">
              <h3 data-en="Audio">音频</h3>
              <div data-slider="volume" data-unit="%" data-range="0 100 100" data-en="Playback volume">接收音量</div>
              <label class="switch-row"><span data-en="Mute receiver">接收静音</span><input id="muted" type="checkbox"></label>
            </div>
            <div class="card">
              <h3 data-en="Template backup and restore">模板备份与恢复</h3>
              <p class="muted" data-en="Includes standby layout, branding and wallpaper preferences. Device names, credentials, network settings and media files stay on this Mac.">模板包含待机布局、品牌展示和壁纸选项。设备名称、凭据、网络设置和素材文件仅留在本机。</p>
              <div class="btn-row">
                <button class="btn btn-primary" id="export" type="button" data-en="Export template">导出模板</button>
                <button class="btn" id="choose" type="button" data-en="Import template">导入模板</button>
                <input id="import" type="file" accept=".json,application/json" hidden>
              </div>
            </div>
          </section>
        </fieldset></form>
      </main>
    </div>
    <script>\#(receiverPageLogic)</script>
    </body></html>
    """#
}
