import QuickScreenSystem
import WebKit
import XCTest

/// Exercise the bundled UI with WebKit and the actual ephemeral loopback listener.
final class ReceiverPageTests: XCTestCase {
    @MainActor
    private func withPage(width: CGFloat = 1150, loopback: Bool = false,
                          run: @MainActor (WKWebView, MacReceiver) async throws -> Void) async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let receiver = MacReceiver(directory: root)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: width, height: 820), configuration: configuration)
        defer {
            web.stopLoading()
            receiver.stop()
            try? FileManager.default.removeItem(at: root)
        }
        var config = receiver.settings
        config.name = "Room & <b>厅</b>"
        config.pin = "6158"
        try receiver.save(config)
        if loopback { try receiver.start(host: "127.0.0.1", port: 0) }
        let url = try await receiver.settingsURL()
        web.load(URLRequest(url: url))
        for _ in 0..<120 {
            if try await web.evaluateJavaScript("document.querySelector('[name=name]')?.value || ''") as? String == config.name {
                return try await run(web, receiver)
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        let message = try await web.evaluateJavaScript("document.body?.innerText.slice(0,150) || ''") as? String
        XCTFail("Settings unavailable: \(message ?? "")")
    }

    @MainActor
    func testOutputSelectionBelongsToLocalSettingsAndStartsPrivate() async throws {
        try await withPage { web, receiver in
            let result = try await web.evaluateJavaScript("""
                (() => {
                  const picker = document.getElementById('outputScreen');
                  const allow = document.getElementById('allowDisplaySelection');
                  if (!picker || !allow || allow.checked || picker.value !== 'auto') return false;
                  picker.value = 'primary';
                  picker.dispatchEvent(new Event('change', {bubbles:true}));
                  allow.click();
                  document.getElementById('save').click();
                  return true;
                })()
                """)
            XCTAssertEqual(result as? Bool, true)
            for _ in 0..<50 where !receiver.settings.allowDisplaySelection {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(receiver.settings.outputScreen, "primary")
            XCTAssertTrue(receiver.settings.allowDisplaySelection)
        }
    }

    @MainActor
    func testFreshStandbyDefaultsAndExistingPreferences() async throws {
        try await withPage { web, receiver in
            let initial = try await web.evaluateJavaScript("""
            ['template','cardTheme','qrSizeDp'].map(k=>document.getElementById(k).value)
            """) as? [String]
            XCTAssertEqual(initial, ["minimal", "dark", "30"])
            XCTAssertEqual(receiver.settings.qrSizeDp, 30)
            let thumbnails = try await web.callAsyncJavaScript("""
                const el=k=>document.getElementById(k), gallery=el('wallpaperList');
                for (let n=0;n<6 && !el('previewBackdrop').naturalWidth;n++)
                    await new Promise(done=>setTimeout(done,50));
                const rows=gallery.querySelectorAll('img');
                return rows.length===3 && !gallery.querySelector('[data-action]') &&
                    !el('previewBackdrop').hidden && el('previewBackdrop').naturalWidth>0;
                """, arguments: [:], in: nil, contentWorld: .page)
            XCTAssertEqual(thumbnails as? Bool, true)
            XCTAssertTrue(receiver.wallpaperURLs.isEmpty)
            var previous = receiver.settings
            previous.template = "classic"
            previous.qrSizeDp = 84
            previous.cardTheme = "light"
            try receiver.save(previous)
            XCTAssertEqual(receiver.settings, previous)
        }
    }

    @MainActor
    func testLocalPageLanguageThemeAndStatusDoNotExposeSecrets() async throws {
        try await withPage { web, _ in
            let flags = try await web.evaluateJavaScript("""
                (() => {
                  const id = x => document.getElementById(x);
                  if (!id('language') || !id('theme')) return [];
                  const set = (x,y) => {id(x).value=y;id(x).dispatchEvent(new Event('change'))};
                  set('language','en'); set('theme','dark');
                  const english = document.documentElement.lang === 'en' && document.body.innerText.includes('Receiver settings');
                  set('language','zh-CN');
                  return [english,document.body.innerText.includes('接收设置'),
                    document.documentElement.dataset.theme==='dark', !location.hash,
                    !!id('connection') && !!id('activity') && !!id('result'),
                    !document.body.innerHTML.includes('6158'),!id('pin').value,
                    id('previewName').textContent === 'Room & <b>厅</b>' && !id('previewName').children.length,
                    document.documentElement.scrollWidth <= window.innerWidth];
                })()
                """) as? [Bool]
            XCTAssertEqual(flags, Array(repeating: true, count: 9))
        }
    }
}

extension ReceiverPageTests {
    @MainActor
    func testMobileSettingsRoundTripAndResetWithExplicitNetworkConfirmation() async throws {
        try await withPage(width: 350) { web, receiver in
            let flags = try await web.evaluateJavaScript("""
                (() => {
                  const id=x=>document.getElementById(x);
                  if(!id('volume')) return [];
                  function set(x,v){
                    if(typeof v === 'boolean') id(x).checked=v;
                    else id(x).value=v;
                    id(x).dispatchEvent(new Event('input',{bubbles:true}));
                  }
                  id('previewToggle').click();
                  const sizeOK=document.documentElement.scrollWidth<=window.innerWidth;
                  id('previewToggle').click();
                  set('name','測'.repeat(20));
                  const invalid=!id('prefs').checkValidity();
                  id('reset').click();
                  const reset=id('name').value==='Room & <b>厅</b>' && id('save').disabled;
                  set('presentation','standby');set('policy','lock');set('name','Tangerine');
                  if(id('airPlayResolution')?.value!=='auto'||id('airPlayFPS')?.value!=='auto')return [];
                  set('airPlayResolution','5k');set('airPlayFPS','30');
                  set('airPlay',false);set('dlna',false);set('dynamicPin',true);
                  set('volume',38);set('loadingScalePct',63);set('muted',true);set('debug',true);set('alwaysOnTop',true);
                  set('template','meeting');set('aspect','fill');set('wallpaperInterval',52);
                  set('wallpaperMotion','pan');
                  for(const key of ['standbyClock','standbyDate','standbyGuide','wallpaper4K','wallpaperHDR'])set(key,false);
                  set('diagnostics',true);
                  let asked=false;
                  window.confirm=()=>{asked=true;return false};
                  id('save').click();
                  const blocked=asked&&!id('save').disabled;
                  window.confirm=()=>true;
                  id('save').click();
                  return [sizeOK,invalid,reset,blocked,id('preview').dataset.template==='meeting',
                          document.documentElement.scrollWidth<=window.innerWidth];
                })()
                """) as? [Bool]
            XCTAssertEqual(flags,Array(repeating:true,count:6))
            guard flags?.count == 6 else { return }
            for _ in 0..<40 where receiver.settings.name != "Tangerine" {
                try await Task.sleep(for: .milliseconds(50))
            }
            let s = receiver.settings
            XCTAssertEqual(s.name, "Tangerine")
            XCTAssertEqual(s.presentation, "standby")
            XCTAssertEqual(s.policy.rawValue, "lock")
            XCTAssertTrue(s.diagnostics && s.dynamicPin && s.debug && s.alwaysOnTop && s.muted)
            XCTAssertFalse(s.airPlay || s.dlna)
            XCTAssertEqual(s.airPlayResolution, "5k")
            XCTAssertEqual(s.airPlayFPS, "30")
            XCTAssertEqual(s.volume,38)
            XCTAssertEqual(s.loadingScalePct,63)
            XCTAssertEqual(s.wallpaperInterval,52)
            XCTAssertEqual(s.wallpaperMotion,"pan")
            XCTAssertFalse(s.wallpaper4K || s.wallpaperHDR || s.standbyGuide || s.standbyDate || s.standbyClock)
            XCTAssertEqual(s.aspect,"fill")
            XCTAssertEqual(s.template,"meeting")
            XCTAssertEqual(s.pin,"6158")
            XCTAssertNil(receiver.endpoint)
        }
    }
}

extension ReceiverPageTests {
    @MainActor
    func testStandbyPreviewAndTemplateImportExportExcludeDeviceDetails() async throws {
        try await withPage { web, receiver in
            let flags = try await web.callAsyncJavaScript("""
                const id=x=>document.getElementById(x);
                if (!id('export') || !id('import'))return [];
                function set(x,v){
                  if(typeof v==='boolean')id(x).checked=v;
                  else id(x).value=v;
                  id(x).dispatchEvent(new Event('input',{bubbles:true}));
                }
                set('template','meeting');
                for(const x of ['standbyGuide','standbyDate','standbyClock','wallpaper4K','wallpaperHDR'])set(x,false);
                set('wallpaperMotion','breathe');
                const invisible=['instructions','previewTime','previewDate'].every(x=>id(x).hidden);
                let output;
                URL.createObjectURL=b=>{output=b;return 'blob:fixture'};
                HTMLAnchorElement.prototype.click=()=>{};
                id('export').click();
                const body=JSON.parse(await output.text());
                const keys=['version','template','wallpaperInterval','wallpaperMotion','wallpaper4K','wallpaperHDR',
                  'standbyClock','standbyDate','standbyGuide'];
                const safe=keys.every(key=>key in body) && !['pin','wifiPassword','wifiSsid','name','customBroadcastName','diagnostics','controlPort','webPort','keepScreenOn'].some(k=>k in body) && body.wallpaperMotion==='breathe'
                  && !body.standbyDate && !body.standbyClock && !body.standbyGuide && !body.wallpaper4K && !body.wallpaperHDR;
                id('reset').click();
                async function load(data,approve){
                  window.confirm=()=>approve;
                  const upload=new DataTransfer();
                  upload.items.add(new File([JSON.stringify(data)],'template.json',{type:'application/json'}));
                  id('import').files=upload.files;
                  id('import').dispatchEvent(new Event('change',{bubbles:true}));
                  await new Promise(resolve=>setTimeout(resolve,50));
                }
                await load({...body,name:'unsafe',pin:null,diagnostics:true},true);
                const blocked=id('save').disabled && !id('diagnostics').checked && id('template').value==='minimal';
                await load({...body,wallpaperInterval:1},true);
                const validated=id('save').disabled;
                await load(body,false);
                const cancelled=id('save').disabled;
                await load(body,true);
                return [safe,invisible,blocked,validated,cancelled,!id('save').disabled,
                        id('template').value==='meeting',id('wallpaperMotion').value==='breathe'];
                """, arguments: [:], in: nil, contentWorld: .page) as? [Bool]
            XCTAssertEqual(flags, Array(repeating: true, count: 8))
            XCTAssertEqual(receiver.settings.template,"minimal")
            XCTAssertEqual(receiver.settings.pin,"6158")
        }
    }
}

extension ReceiverPageTests {
    @MainActor
    func testReplacedAdminLinkCannotChangeSettingsOrLeavePINInDOM() async throws {
        try await withPage { web, receiver in
            _ = try await receiver.settingsURL()
            let values = try await web.callAsyncJavaScript("""
                const id=x=>document.getElementById(x);
                window.confirm=()=>true;
                id('pin').value='9406';
                id('pin').dispatchEvent(new Event('input',{bubbles:true}));
                id('save').click();
                for(let i=0;i<60 && id('connection').dataset.state!=='error';i++){
                  await new Promise(resolve=>setTimeout(resolve,40));
                }
                return [id('connection').dataset.state==='error', !id('retry').hidden, id('save').disabled, !id('pin').value];
                """, arguments: [:], in: nil, contentWorld: .page) as? [Bool]
            XCTAssertEqual(values,[true,true,true,true])
            XCTAssertEqual(receiver.settings.pin,"6158")
        }
    }
}

extension ReceiverPageTests {
    @MainActor
    func testTVAdministrationTabsBrandControlsAndResponsiveNavigation() async throws {
        for width in [CGFloat(350),CGFloat(1370)] {
            try await withPage(width: width) { web, _ in
                let checks = try await web.evaluateJavaScript("""
                    (() => {
                      const el=x=>document.getElementById(x);
                      const tabs=[...document.querySelectorAll('[role=tab]')];
                      if(tabs.length!==4)return [];
                      el('language').value='zh-CN';el('language').dispatchEvent(new Event('change'));
                      const headings=tabs.map(x=>x.textContent.trim()).join(',')==='品牌展示,布局图库,投屏安全,系统运维';
                      const visible=tabs.every(tab=>{
                        tab.click();
                        return !el(tab.getAttribute('aria-controls')).hidden &&
                          document.querySelectorAll('[role=tabpanel]:not([hidden])').length===1 &&
                          document.documentElement.scrollWidth<=window.innerWidth &&
                          tab.getAttribute('aria-selected')==='true';
                      });
                      tabs[0].click();
                      const cards=[...el('tab-brand').querySelectorAll('.card h3')].map(x=>x.textContent);
                      const labels=['房间名称与投屏发现名','公司 / 组织 Logo','品牌标题与排版对齐',
                                    '右侧显示区域尺寸、边距与透明度','左下角配置二维码样式','时钟、日期与引导信息'];
                      if(el('previewArea').hidden)el('previewToggle').click();const box=el('preview').getBoundingClientRect();
                      tabs[0].dispatchEvent(new KeyboardEvent('keydown',{key:'ArrowRight',bubbles:true}));
                      return [headings,visible,labels.every(x=>cards.includes(x)),
                              el('tab-layout').querySelectorAll('.layout-card').length===3,
                              !el('tab-layout').hidden,Math.abs(box.width/box.height-16/9)<.04];
                    })()
                    """) as? [Bool]
                XCTAssertEqual(checks,Array(repeating:true,count:6))
            }
        }
    }
}

extension ReceiverPageTests {
    @MainActor
    func testAndroidBrandRangesLivePreviewAndWriteOnlyGuestPassword() async throws {
        try await withPage(width: 1340) { web, receiver in
            let checks = try await web.evaluateJavaScript("""
                (()=>{
                  const el=x=>document.getElementById(x);
                  const ranges={logoHeightDp:[24,160],titleFontSizeSp:[18,64],roomFontSizeSp:[16,48],
                    timeFontSizeSp:[32,96],dateFontSizeSp:[12,32],panelWidthPct:[24,58],panelBgOpacityPct:[0,100],
                    panelMarginTopDp:[0,96],panelMarginLeftDp:[0,96],panelMarginRightDp:[0,96],
                    panelMarginBottomDp:[0,96],qrSizeDp:[24,180],loadingScalePct:[40,120]};
                  if(!el('logoHeightDp'))return [];
                  const limits=Object.entries(ranges).every(([key,[lo,hi]])=>+el(key).min===lo && +el(key).max===hi);
                  function input(x,v){
                    el(x).value=v;
                    el(x).dispatchEvent(new Event('input',{bubbles:true}));
                  }
                  input('panelWidthPct',55);el('resetPanel').click();
                  const reset=el('panelWidthPct').value==='38';
                  input('panelWidthPct',45);input('panelBgOpacityPct',65);
                  input('companyName','Orange & <i>Studio</i>');input('wifiSsid','Guest');
                  input('wifiPassword','GUEST-SECRET');input('customBroadcastName','Meeting room');
                  input('wallpaperInterval',0);
                  for (const [key,v] of [['infoAlign','center'],['cardTheme','light'],['template','minimal']]){
                    document.querySelector('[data-group='+key+'] [data-value='+v+']').click();
                  }
                  const preview=el('preview');
                  const ratio=el('panel').getBoundingClientRect().width/preview.getBoundingClientRect().width;
                  const flags=[limits,reset,Math.abs(ratio-(.45-56/960))<.01,el('panel').classList.contains('light'),
                    !preview.textContent.includes('GUEST-SECRET'),el('previewCompany').textContent==='Orange & <i>Studio</i>',
                    el('prefs').checkValidity(),!el('save').disabled];
                  window.confirm=()=>true;
                  el('save').click();
                  return flags;
                })()
                """) as? [Bool]
            XCTAssertEqual(checks, Array(repeating:true,count:8))
            guard checks?.count == 8 else { return }
            for _ in 0..<60 where receiver.settings.panelWidthPct != 45 { try await Task.sleep(for:.milliseconds(50)) }
            let settings = receiver.settings
            XCTAssertEqual(settings.infoAlign,"center")
            XCTAssertEqual(settings.template,"minimal")
            XCTAssertEqual(settings.cardTheme,"light")
            XCTAssertEqual(settings.panelBgOpacityPct,65)
            XCTAssertEqual(settings.wallpaperInterval,0)
            XCTAssertEqual(settings.wifiPassword,"GUEST-SECRET")
            XCTAssertEqual(settings.customBroadcastName,"Meeting room")
            // The server commits before WebKit receives the save acknowledgement.
            for _ in 0..<60 {
                if try await web.evaluateJavaScript("!document.querySelector('#wifiPassword').value") as? Bool == true { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            let cleared = try await web.evaluateJavaScript("!document.querySelector('#wifiPassword').value && !document.body.innerHTML.includes('GUEST-SECRET')") as? Bool
            XCTAssertEqual(cleared,true)
        }
    }
}

extension ReceiverPageTests {
    @MainActor
    func testWebKitUploadsPreviewsReordersAndDeletesOnlyChosenAssets() async throws {
        try await withPage(width: 1340) { web, _ in
            let result = try await web.callAsyncJavaScript("""
                const el=x=>document.getElementById(x), list=el('wallpaperList');
                function upload(key,files){
                  const transfer=new DataTransfer();
                  files.forEach(x=>transfer.items.add(x));
                  el(key).files=transfer.files;
                  el(key).dispatchEvent(new Event('change',{bubbles:true}));
                }
                async function fixture(color){
                  const canvas=document.createElement('canvas');
                  canvas.width=320;canvas.height=180;
                  const ctx=canvas.getContext('2d');
                  ctx.fillStyle=color;ctx.fillRect(0,0,320,180);
                  const blob=Uint8Array.from(atob(canvas.toDataURL().split(',')[1]),x=>x.charCodeAt(0));
                  return new File([blob],'private-filename.png',{type:'image/png'});
                }
                async function waitUntil(f){
                  const limit=Date.now()+4000;while(!f()&&Date.now()<limit)await new Promise(done=>setTimeout(done,30));
                  return f();
                }
                el('name').value='Pending room';
                el('name').dispatchEvent(new Event('input',{bubbles:true}));
                upload('logoFile',[await fixture('purple')]);
                if(!await waitUntil(()=>el('logoPreview').naturalWidth>0))return ['logo',el('logoStatus').textContent];
                const logo=el('previewLogo').naturalWidth>0 && !el('deleteLogo').disabled;
                upload('wallpaperFiles',[await fixture('red'),await fixture('blue')]);
                if(!await waitUntil(()=>list.children.length===2&&el('previewBackdrop').naturalWidth>0))return ['wallpaper',el('wallpaperStatus').textContent];
                const first=list.children[0].dataset.id;
                list.children[0].querySelector('[data-action=down]').click();
                const reordered=await waitUntil(()=>list.children[1]?.dataset.id===first);
                window.confirm=()=>false;
                el('deleteLogo').click();
                const blocked=!!el('logoPreview').src;
                window.confirm=()=>true;
                list.children[0].querySelector('[data-action=delete]').click();
                const removed=await waitUntil(()=>list.children.length===1 && list.children[0].dataset.id===first);
                el('deleteLogo').click();
                const cleared=await waitUntil(()=>!el('logoPreview').hasAttribute('src'));
                return [logo,reordered,blocked,removed,cleared,!document.body.innerHTML.includes('private-filename'),
                  !el('save').disabled,el('name').value==='Pending room'];
                """, arguments: [:], in: nil, contentWorld: .page)
            XCTAssertEqual(result as? [Bool], Array(repeating:true,count:8),String(describing:result))
        }
    }
}

extension ReceiverPageTests {
    @MainActor
    func testSystemPortsStaySeparateFromTemplatesAndApplyOnlyAfterConfirmation() async throws {
        try await withPage { web, receiver in
            let checks = try await web.evaluateJavaScript("""
                (()=>{
                  const el=x=>document.getElementById(x);
                  if (!el('controlPort'))return [];
                  el('tab-btn-system').click();
                  function set(x,v){
                    el(x).value=v;
                    el(x).dispatchEvent(new Event('input',{bubbles:true}));
                  }
                  const defaults=el('controlPort').value==='9870'&&el('webPort').value==='9980'&&el('keepScreenOn').checked;
                  const off=el('activePorts').textContent.length>0&&!el('activePorts').textContent.includes('9980');
                  set('webPort','9870');
                  const duplicate=!el('prefs').checkValidity();
                  set('controlPort','1023');
                  const reserved=!el('prefs').checkValidity();
                  set('controlPort','17777');set('webPort','65536');
                  const high=!el('prefs').checkValidity();
                  set('webPort','17778');el('keepScreenOn').click();
                  let prompted=false;window.confirm=()=>{prompted=true;return false};
                  el('save').click();
                  const blocked=prompted&&!el('save').disabled;
                  window.confirm=()=>true;el('save').click();
                  return [defaults,off,duplicate,reserved,high,blocked];
                })()
                """) as? [Bool]
            XCTAssertEqual(checks,Array(repeating:true,count:6))
            guard checks?.count == 6 else { return }
            for _ in 0..<40 where receiver.settings.controlPort != 17777 { try await Task.sleep(for:.milliseconds(50)) }
            XCTAssertEqual(receiver.settings.controlPort,17777)
            XCTAssertEqual(receiver.settings.webPort,17778)
            XCTAssertFalse(receiver.settings.keepScreenOn)
            XCTAssertNil(receiver.endpoint)
        }
    }
}

extension ReceiverPageTests {
    @MainActor
    func testGuideQRPreviewUsesLocalThumbnailAndActivePorts() async throws {
        try await withPage(width: 1300, loopback: true) { web, receiver in
            let endpoint = try XCTUnwrap(receiver.endpoint)
            let guide = try XCTUnwrap(endpoint.webPort)
            let checks = try await web.callAsyncJavaScript("""
                const el=x=>document.getElementById(x);
                const img=el('qrImage'), qr=el('previewQR');
                const limit=Date.now()+3000;
                while(img.naturalWidth===0 && Date.now()<limit)await new Promise(resolve=>setTimeout(resolve,40));
                const visible=img.naturalWidth>0&&!qr.hidden&&img.src.startsWith('blob:');
                document.querySelector('[data-group=qrShowText] [data-value=false]').click();
                const iconOnly=el('qrText').hidden;
                el('showQR').click();
                const portLabel=el('activePorts').textContent;
                return [visible,iconOnly,qr.hidden,portLabel.includes(String(control)),
                        portLabel.includes(String(guide)),!el('privacyStop').hidden,!el('save').disabled];
                """, arguments: ["control":Int(endpoint.port), "guide":Int(guide)], in:nil, contentWorld:.page) as? [Bool]
            XCTAssertEqual(checks,Array(repeating:true,count:7))
        }
    }
}

extension ReceiverPageTests {
    @MainActor
    func testDebugToggleImmediatelyUpdatesCurrentDisplayAndSurvivesReopening() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let session = MacReceivingSession(directory: root, display: ReceiverWindow(present: false))
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 1100, height: 760), configuration: configuration)
        defer {
            web.stopLoading()
            session.stop()
            try? FileManager.default.removeItem(at: root)
        }
        let receiver = session.service
        // Enter the same Direct presentation as a sender without advertising a receiver on the LAN.
        try session.start(host:"127.0.0.1", port:0)
        receiver.onStart?()
        session.display.show(player:nil,fullscreen:false)
        let content = try XCTUnwrap(session.display.window?.contentView)
        func openSettings() async throws {
            let url = try await receiver.settingsURL()
            web.load(URLRequest(url: url))
            for _ in 0..<120 {
                let ready = try await web.evaluateJavaScript("""
                    location.port === '\(try XCTUnwrap(url.port))' &&
                    document.querySelector('#connection')?.dataset.state === 'ok'
                    """) as? Bool
                if ready == true {
                    _ = try await web.evaluateJavaScript("document.querySelector('#tab-btn-system').click()")
                    return
                }
                try await Task.sleep(for:.milliseconds(50))
            }
            XCTFail("Settings did not load")
        }
        try await openSettings()
        XCTAssertFalse(receiver.settings.debug)
        _ = try await web.evaluateJavaScript("document.querySelector('#debug').click()")
        for _ in 0..<35 where !receiver.settings.debug { try await Task.sleep(for:.milliseconds(30)) }
        XCTAssertTrue(receiver.settings.debug)
        XCTAssertFalse(receiver.settings.diagnostics)
        XCTAssertTrue(session.display.debugText.contains("Direct"))
        let expected = ["TV分辨","设备型号","系统版本","网络与IP","CPU信息","内存信息","硬件解码","投屏状态","传入流","视频链路","码率带宽","质量延迟","传输统计"]
        let labels = session.display.debugText.split(separator:"\n").dropFirst().map { String($0.prefix { $0 != ":" }) }
        XCTAssertEqual(labels, expected)
        XCTAssertTrue(content.subviews.compactMap { $0 as? NSTextField }.contains { $0.stringValue.contains("Direct") })
        XCTAssertTrue(MacReceiver(directory: root).settings.debug)
        guard receiver.settings.debug else { return }
        try await openSettings()
        let checked = try await web.evaluateJavaScript("""
            document.querySelector('#debug').checked && document.querySelector('#save').disabled
            """) as? Bool
        XCTAssertEqual(checked,true)
        _ = try await web.evaluateJavaScript("document.querySelector('#debug').click()")
        for _ in 0..<35 where receiver.settings.debug { try await Task.sleep(for:.milliseconds(30)) }
        XCTAssertFalse(receiver.settings.debug)
        XCTAssertEqual(session.display.debugText,"")
        XCTAssertFalse(content.subviews.compactMap { $0 as? NSTextField }.contains { $0.stringValue.contains("Direct") })
    }
}

extension ReceiverPageTests {
    @MainActor
    func testDesktopDisplayChangesMergeWithUnrelatedWebDraftOnFocus() async throws {
        try await withPage(width: 390) { web, receiver in
            _ = try await web.evaluateJavaScript("""
                document.getElementById('volume').value = '37';
                document.getElementById('volume').dispatchEvent(new Event('input',{bubbles:true}));
                """)
            var settings = receiver.settings
            settings.showStandby = true
            settings.preferredDisplayMode = .pip
            settings.alwaysOnTop = true
            settings.debug = true
            try receiver.save(settings)
            let flags = try await web.callAsyncJavaScript("""
                const el=x=>document.getElementById(x);
                window.dispatchEvent(new Event('focus'));
                const until=Date.now()+2500;
                while(!el('debug').checked && Date.now()<until) await new Promise(done=>setTimeout(done,25));
                const flags=[el('presentation').value==='standby',el('displayMode')?.value==='pip',
                             el('alwaysOnTop').checked,el('debug').checked,el('volume').value==='37',
                             !el('save').disabled];
                el('save').click();
                while(el('controls').disabled && Date.now()<until) await new Promise(done=>setTimeout(done,25));
                return [...flags,el('save').disabled];
                """,arguments:[:],in:nil,contentWorld:.page) as? [Bool]
            XCTAssertEqual(flags,Array(repeating:true,count:7))
            settings.volume = 37
            XCTAssertEqual(receiver.settings, settings)
        }
    }

    @MainActor
    func testStandbyOnlySaveRetainsDesktopModeChangedBeforeNextPoll() async throws {
        try await withPage { web, receiver in
            var settings = receiver.settings
            settings.preferredDisplayMode = .pip
            try receiver.save(settings)
            let flags = try await web.callAsyncJavaScript("""
                const el=x=>document.getElementById(x);
                el('presentation').value='standby';
                el('presentation').dispatchEvent(new Event('input',{bubbles:true}));
                el('save').click();
                const until=Date.now()+2500;
                while(el('controls').disabled && Date.now()<until) await new Promise(done=>setTimeout(done,25));
                return [el('presentation').value==='standby',el('displayMode').value==='pip',el('save').disabled];
                """,arguments:[:],in:nil,contentWorld:.page) as? [Bool]
            XCTAssertEqual(flags,[true,true,true])
            XCTAssertTrue(receiver.settings.showStandby)
            XCTAssertEqual(receiver.settings.preferredDisplayMode, .pip)
        }
    }

    @MainActor
    func testWebDisplayDraftSurvivesDebugActionAndResetUsesDesktopFullscreen() async throws {
        try await withPage { web, receiver in
            var settings = receiver.settings
            settings.preferredDisplayMode = .fullscreen
            try receiver.save(settings)
            let flags = try await web.callAsyncJavaScript("""
                const el=x=>document.getElementById(x);
                el('displayMode').value='pip';
                el('displayMode').dispatchEvent(new Event('input',{bubbles:true}));
                el('debug').click();
                const until=Date.now()+2500;
                while(el('controls').disabled && Date.now()<until) await new Promise(done=>setTimeout(done,25));
                const draft=el('displayMode').value==='pip' && !el('save').disabled;
                el('reset').click();
                return [draft,el('displayMode').value==='fullscreen',el('presentation').value==='silent',
                        el('debug').checked,el('save').disabled];
                """,arguments:[:],in:nil,contentWorld:.page) as? [Bool]
            XCTAssertEqual(flags,Array(repeating:true,count:5))
            settings.debug = true
            XCTAssertEqual(receiver.settings, settings)
        }
    }

    @MainActor
    func testWebStandbyAndDisplayModeRoundTripIndependently() async throws {
        try await withPage { web, receiver in
            for standby in [true, false] {
                for mode in ["fullscreen", "pip", "window"] {
                    let ok = try await web.callAsyncJavaScript("""
                        const el=x=>document.getElementById(x);
                        el('displayMode').value=mode;
                        el('presentation').value=standby?'standby':'silent';
                        el('presentation').dispatchEvent(new Event('input',{bubbles:true}));
                        el('save').click();
                        const until=Date.now()+2500;
                        while(el('controls').disabled && Date.now()<until) await new Promise(done=>setTimeout(done,25));
                        return el('displayMode').value===mode && el('presentation').value===(standby?'standby':'silent')
                          && el('presentationHint').hidden===standby && el('save').disabled;
                        """,arguments:["mode":mode,"standby":standby],in:nil,contentWorld:.page) as? Bool
                    XCTAssertEqual(ok,true)
                    XCTAssertEqual(receiver.settings.presentation, standby ? "standby" : (mode == "fullscreen" ? "fullscreen" : "silent"))
                    XCTAssertEqual(receiver.settings.preferredDisplayMode.rawValue, mode)
                }
            }
        }
    }

    @MainActor
    func testDebugChangesPreserveUnrelatedDraftsAndResyncWhenWindowRegainsFocus() async throws {
        try await withPage { web, receiver in
            let initial = receiver.settings
            let draft = try await web.callAsyncJavaScript("""
                const el=x=>document.getElementById(x);
                el('name').value='Unpublished room';
                el('name').dispatchEvent(new Event('input',{bubbles:true}));
                el('diagnostics').click();
                el('pin').value='3434';
                el('pin').dispatchEvent(new Event('input',{bubbles:true}));
                el('tab-btn-system').click();
                el('debug').click();
                const until=Date.now()+2500;
                while(el('controls').disabled && Date.now()<until)await new Promise(done=>setTimeout(done,25));
                return [el('debug').checked,el('diagnostics').checked,el('name').value==='Unpublished room',
                  el('pin').value==='3434',!el('save').disabled,!el('reset').disabled];
                """,arguments:[:],in:nil,contentWorld:.page) as? [Bool]
            XCTAssertEqual(draft,Array(repeating:true,count:6))
            var expected = initial
            expected.debug = true
            XCTAssertEqual(receiver.settings, expected)
            // The local desktop also controls the same option. On focus, refresh
            // just the live option even when another tab has an unsaved draft.
            try receiver.save(initial)
            _ = try await web.evaluateJavaScript("window.dispatchEvent(new Event('focus'))")
            for _ in 0..<30 {
                if try await web.evaluateJavaScript("document.getElementById('debug').checked") as? Bool == false { break }
                try await Task.sleep(for:.milliseconds(30))
            }
            let after = try await web.evaluateJavaScript("""
                (() => {
                    const el=x=>document.getElementById(x);
                    const flags=[!el('debug').checked,el('diagnostics').checked,el('name').value==='Unpublished room',
                                 el('pin').value==='3434',!el('save').disabled];
                    el('reset').click();
                    return [...flags,!el('debug').checked,!el('diagnostics').checked,el('save').disabled];
                })()
                """) as? [Bool]
            XCTAssertEqual(after, Array(repeating:true,count:8))
        }
    }

    @MainActor
    func testDebugSwitchRevertsOnExpiredAdminPageWithoutDroppingOtherEdits() async throws {
        try await withPage { web, receiver in
            _ = try await receiver.settingsURL()
            let status = try await web.callAsyncJavaScript("""
                const el=x=>document.getElementById(x);
                el('name').value='Keep this draft';
                el('name').dispatchEvent(new Event('input',{bubbles:true}));
                el('tab-btn-system').click();
                el('debug').click();
                const until=Date.now()+2500;
                while(el('connection').dataset.state!=='error' && Date.now()<until)
                    await new Promise(done=>setTimeout(done,25));
                return [!el('debug').checked,el('connection').dataset.state==='error',
                        el('debugStatus').classList.contains('warn'),el('name').value==='Keep this draft'];
                """,arguments:[:],in:nil,contentWorld:.page) as? [Bool]
            XCTAssertEqual(status,Array(repeating:true,count:4))
            XCTAssertFalse(receiver.settings.debug || receiver.settings.diagnostics)
        }
    }
}
