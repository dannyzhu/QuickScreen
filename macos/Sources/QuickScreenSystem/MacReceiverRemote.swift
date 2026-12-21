import Foundation
import Observation

/// Dedicated, session-scoped playback controls. Never serves settings or media.
@MainActor @Observable
public final class MacReceiverRemote {
    public private(set) var url: URL?
    public private(set) var isActive = false
    private var listener: ReceiverHTTP?
    private var generation = UUID()
    private var grant: String?
    private var commandWindow = ContinuousClock.now
    private var commandCount = 0
    private var deadline = ContinuousClock.now
    @ObservationIgnored private var timer: Task<Void, Never>?
    private let ticketLifetime: Duration
    private let controlLifetime: Duration

    public convenience init() {
        self.init(ticketLifetime: .seconds(90), controlLifetime: .seconds(1800))
    }

    init(ticketLifetime: Duration, controlLifetime: Duration) {
        self.ticketLifetime = ticketLifetime
        self.controlLifetime = controlLifetime
    }

    private func expire(after duration: Duration) {
        timer?.cancel()
        deadline = .now + duration
        timer = Task { [weak self, deadline] in
            do { try await Task.sleep(until: deadline, clock: .continuous) }
            catch { return }
            guard !Task.isCancelled else { return }
            self?.revoke()
        }
    }

    public func revoke() {
        generation = UUID()
        timer?.cancel()
        timer = nil
        grant = nil
        commandCount = 0
        url = nil
        isActive = false
        listener?.stop()
        listener = nil
    }

    isolated deinit { revoke() }

    private static func available(_ s: MacReceivingSession) -> Bool {
        s.enabled && !s.source.isEmpty && !s.paused && !s.service.reconnecting && !s.service.sending
    }

    @discardableResult
    public func issue(for session: MacReceivingSession) throws -> URL {
        revoke()
        guard Self.available(session), let host = session.service.endpoint?.host else {
            throw CocoaError(.userCancelled)
        }
        let instance = generation
        let source = session.source
        let http = try ReceiverHTTP(host: host, port: 0) { [weak self, weak session] request in
            guard let self, self.generation == instance else { return .init(410) }
            guard self.deadline > .now, let session, Self.available(session), session.source == source,
                  session.service.endpoint?.host == host else {
                self.revoke()
                return .init(410)
            }
            return self.handle(request, session)
        }
        guard let invitation = URL(string: "http://\(host):\(http.port)/#\(UUID().uuidString)") else {
            http.stop()
            throw URLError(.badURL)
        }
        listener = http
        url = invitation
        isActive = true
        expire(after: ticketLifetime)
        return invitation
    }

    private static func json(_ data: [String: Any]) -> ReceiverHTTP.Response {
        guard let encoded = try? JSONSerialization.data(withJSONObject: data) else { return .init(500) }
        return .init(200, encoded)
    }

    private func handle(_ request: ReceiverHTTP.Request, _ s: MacReceivingSession) -> ReceiverHTTP.Response {
        let line = request.line.split(separator: " ")
        guard line.count == 3 else { return .init(400) }
        if line[0] == "GET", line[1] == "/" {
            return .init(200, Data(Self.page.utf8), mime: "text/html")
        }
        if line[0] == "POST" {
            guard let host = request.headers["host"], request.headers["origin"] == "http://" + host,
                  request.headers["content-type"] == "application/json" else { return .init(403) }
            guard request.body.count <= 512 else { return .init(413) }
        }
        if line[0] == "POST", line[1] == "/api/v1/remote/claim" {
            guard let ticket = url?.fragment,
                  let payload = try? JSONDecoder().decode([String: String].self, from: request.body),
                  payload == ["ticket": ticket] else { return .init(401) }
            url = nil
            let token = UUID().uuidString
            grant = token
            expire(after: controlLifetime)
            return Self.json(["token": token])
        }
        guard let grant, request.headers["authorization"] == "Bearer " + grant else { return .init(401) }
        if line[0] == "GET", line[1] == "/api/v1/remote/state" { return snapshot(s) }
        if line[0] == "POST", line[1] == "/api/v1/remote/command" {
            if .now >= commandWindow + .seconds(1) {
                commandWindow = .now
                commandCount = 0
            }
            guard commandCount < 20 else { return .init(429) }
            commandCount += 1
            guard let args = try? JSONDecoder().decode([String: String].self, from: request.body),
                  let action = args["action"],
                  args.keys.allSatisfy({ $0 == "action" || $0 == "value" }) else { return .init(400) }
            return control(s, action: action, value: args["value"] ?? "")
        }
        return .init(404)
    }

    private func snapshot(_ s: MacReceivingSession) -> ReceiverHTTP.Response {
        let player = s.player
        var data: [String: Any] = [
            "media": player.isActive, "aspect": s.display.aspect,
            "volume": player.isActive ? player.volume : s.playback.volume,
            "muted": player.isActive ? player.muted : s.playback.muted
        ]
        if player.isActive {
            data["playing"] = player.isPlaying
            data["position"] = player.position
            data["duration"] = player.duration
            data["rate"] = player.rate
            data["subtitles"] = player.subtitleNames
            data["subtitle"] = player.selectedSubtitle ?? -1
            data["heights"] = player.heights
            data["height"] = player.selectedHeight ?? 0
        }
        return Self.json(data)
    }

    private func control(_ s: MacReceivingSession, action: String, value: String) -> ReceiverHTTP.Response {
        let player = s.player
        switch action {
        case "end":
            revoke()
            s.endSession()
            return Self.json(["ended": true])
        case "volume":
            guard let level = Float(value), (0...1).contains(level) else { return .init(400) }
            if player.isActive { player.volume = level } else { s.playback.volume = level }
        case "mute":
            guard let flag = Bool(value) else { return .init(400) }
            if player.isActive { player.muted = flag } else { s.playback.muted = flag }
        case "aspect":
            guard ["fit", "fill", "stretch"].contains(value) else { return .init(400) }
            s.display.aspect = value
        case "resume", "pause", "seek", "rate", "subtitle", "height":
            guard player.isActive else { return .init(409) }
            switch action {
            case "resume": player.resume()
            case "pause": player.pause()
            case "seek":
                guard let seconds = Double(value), player.duration > 0,
                      (0...player.duration).contains(seconds) else { return .init(400) }
                player.seek(seconds)
            case "rate":
                guard let rate = Float(value), [1, 1.25, 1.5, 1.75, 2].contains(rate) else { return .init(400) }
                player.rate = rate
            case "subtitle":
                guard let index = Int(value), index == -1 || player.subtitleNames.indices.contains(index)
                    else { return .init(400) }
                player.selectSubtitle(index == -1 ? nil : index)
            default:
                guard let height = Int(value), height == 0 || player.heights.contains(height)
                    else { return .init(400) }
                player.selectHeight(height == 0 ? nil : height)
            }
        default: return .init(400)
        }
        return snapshot(s)
    }

    private static let page = #"""
    <!doctype html>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <title>QuickScreen</title>
    <style>
    :root {color-scheme:light dark; font:16px system-ui; --blue:#0869ce; --red:#b52135; --line:#80808042}
    @media(prefers-color-scheme:dark){:root {--red:#ff98a5}}
    * {box-sizing:border-box}
    body {margin:auto; max-width:32rem; padding:26px 18px}
    h1 {font-size:1.65rem; letter-spacing:-.04em; margin:0}
    p {margin:6px 0 22px; color:GrayText}
    [hidden] {display:none !important}
    label {display:grid; gap:8px; font-weight:600; margin:18px 0}
    button, select {width:100%; min-height:48px; border:1px solid var(--line); border-radius:12px;
      font:inherit; background:Canvas; color:CanvasText; padding:.55rem; cursor:pointer}
    input {width:100%; min-height:36px; margin:0; accent-color:var(--blue)}
    #toggle {background:var(--blue); color:white; font-weight:650}
    #end {color:var(--red); font-weight:600; margin-top:10px}
    output {font-variant-numeric:tabular-nums}
    </style>
    <h1>QuickScreen</h1>
    <p role="status" id="status">…</p>
    <main hidden id="controls">
      <section hidden id="media">
        <button id="toggle"></button>
        <label id="timeline"><output id="time" for="seek"></output><input id="seek" type="range" min="0" step="0.1"></label>
        <label><span id="speed"></span><select id="rate"></select></label>
        <label id="tracks"><span id="captions"></span><select id="subtitle"></select></label>
        <label id="quality"><span id="resolution"></span><select id="height"></select></label>
      </section>
      <label><span id="level"></span><input id="volume" type="range" min="0" max="1" step="0.01"></label>
      <button id="mute"></button>
      <label><span id="size"></span><select id="aspect"></select></label>
      <button id="end"></button>
    </main>
    <script>
    (async () => {
      'use strict';
      let ticket=location.hash.slice(1), token='', timer, state={}, serial=0;
      history.replaceState(null,'','/');
      const el=id=>document.getElementById(id);
      const zh=navigator.language.startsWith('zh'), t=(a,b)=>zh?a:b;
      document.documentElement.lang=zh?'zh-Hans':'en';
      const text=(id,value)=>el(id).textContent=value;
      text('speed',t('播放速度','Playback speed'));
      text('captions',t('字幕','Subtitles'));
      text('resolution',t('清晰度','Quality'));
      text('size',t('画面比例','Picture size'));
      text('end',t('结束本次投屏','End casting'));
      const options=(id,items)=>{
        const select=el(id), key=JSON.stringify(items);
        if(select.dataset.items===key) return;
        select.replaceChildren(...items.map(([v,label])=>new Option(label,v)));
        select.dataset.items=key;
      };
      options('rate',[1,1.25,1.5,1.75,2].map(v=>[v,v+'×']));
      options('aspect',[['fit',t('适应屏幕','Fit')],['fill',t('填满屏幕','Fill')],['stretch',t('拉伸','Stretch')]]);
      const clock=x=>Math.floor(x/60)+':'+String(Math.floor(x%60)).padStart(2,'0');
      function draw(s) {
        state=s;
        el('controls').hidden=false;
        el('media').hidden=!s.media;
        text('status',t('本次投屏遥控器','Remote for this session'));
        text('mute',s.muted?t('解除静音','Unmute'):t('静音','Mute'));
        text('level',t('音量','Volume')+'  '+Math.round(s.volume*100)+'%');
        if(s.media) {
          text('toggle',s.playing?t('暂停','Pause'):t('播放','Play'));
          el('timeline').hidden=!(s.duration>0);
          el('seek').max=s.duration;
          text('time',clock(s.position)+' / '+clock(s.duration));
          el('tracks').hidden=!s.subtitles.length;
          el('quality').hidden=!s.heights.length;
          options('subtitle',[[-1,t('关闭','Off')],...s.subtitles.map((name,i)=>[i,name])]);
          options('height',[[0,t('自动','Auto')],...s.heights.map(n=>[n,n+'p'])]);
        }
        for(const id of ['volume','aspect','rate','subtitle','height','seek']) {
          const value=s[id==='seek'?'position':id];
          if(value!==undefined && !el(id).matches(':active')) el(id).value=value;
        }
      }
      function close(message) {
        serial++;
        clearInterval(timer);
        token=ticket='';
        el('controls').hidden=true;
        text('status',message);
      }
      const failed=()=>close(t('连接已失效，请重新扫码。','Connection expired. Scan a new code.'));
      async function send(path,body) {
        const headers={};
        if(token) headers.Authorization='Bearer '+token;
        if(body) headers['Content-Type']='application/json';
        const r=await fetch('/api/v1/remote/'+path,{method:body?'POST':'GET',headers,
          body:body?JSON.stringify(body):undefined,cache:'no-store',credentials:'omit'});
        if(!r.ok) throw Error();
        return r.json();
      }
      async function update(action,value='') {
        const current=++serial;
        try {
          const result=await (action?send('command',{action,value:String(value)}):send('state'));
          if(current!==serial) return;
          if(result.ended) close(t('投屏已结束','Casting ended'));
          else draw(result);
        } catch {if(current===serial) failed()}
      }
      el('toggle').onclick=()=>update(state.playing?'pause':'resume');
      el('mute').onclick=()=>update('mute',!state.muted);
      el('end').onclick=()=>update('end');
      for(const id of ['volume','aspect','rate','subtitle','height','seek'])
        el(id).onchange=()=>update(id,el(id).value);
      try {
        if(!ticket) throw Error();
        token=(await send('claim',{ticket})).token;
        ticket='';
        await update();
        if(token) timer=setInterval(()=>{if(!document.hidden) update()},2000);
      } catch {failed()}
      addEventListener('pagehide',failed);
    })();
    </script>
    """#
}
