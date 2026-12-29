//! Preflight uses a distinct TLS exchange. It never creates a casting session.
//! The receiver owns admission, budgets and the lifetime of its offscreen queue.
use crate::auth::{compute_pin_hmac, generate_nonce, verify_pin_hmac};
use crate::session::{
    connect_tls_client, read_tcp_frame, write_control_msg, write_tcp_frame, ControlMessage,
    SessionError,
};
use serde::{Deserialize, Serialize};
use std::{
    collections::{HashMap, VecDeque},
    future::Future,
    net::{IpAddr, SocketAddr},
    sync::{Arc, Mutex, OnceLock},
    time::{Duration, Instant},
};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
    net::{TcpStream, UdpSocket},
    time::{sleep, timeout},
};
use tokio_rustls::server::TlsStream;
mod desktop;
mod discovery;
mod network;

const FRAME_LIMIT: usize = 1024 * 1024;
const MAX_FRAMES: usize = 60;
const MEDIA_LIMIT: usize = 8 * FRAME_LIMIT;
const LIMIT: Duration = Duration::from_secs(20);
type Result<T> = std::result::Result<T, SessionError>;

#[derive(Default)]
pub(crate) struct Gate(Mutex<State>);
#[derive(Default)]
struct State {
    decoder_attached: bool,
    enabled: bool,
    identity: String,
    run: Option<Run>,
    last: Option<Instant>,
    attempt: Option<Instant>,
}
struct Run {
    id: u64,
    frames: VecDeque<Vec<u8>>,
    decoded: Decode,
    input_complete: bool,
}
#[derive(Default, Serialize, Deserialize, Clone, Copy)]
struct Decode {
    frames: u32,
    total_us: u64,
    hardware: Option<bool>,
}

pub(crate) struct Lease(Arc<Gate>, u64);
impl Drop for Lease {
    fn drop(&mut self) {
        let mut s = self.0 .0.lock().unwrap();
        if s.run.as_ref().is_some_and(|r| r.id == self.1) {
            s.run = None
        }
    }
}
impl Lease {
    fn with<T>(&self, f: impl FnOnce(&mut Run) -> T) -> Result<T> {
        self.0
             .0
            .lock()
            .unwrap()
            .run
            .as_mut()
            .filter(|r| r.id == self.1)
            .map(f)
            .ok_or(SessionError::Closed)
    }
    async fn revoked(&self) {
        while self.with(|_| ()).is_ok() {
            sleep(Duration::from_millis(40)).await
        }
    }
}
impl Gate {
    pub(crate) fn attach_decoder(&self) {
        self.0.lock().unwrap().decoder_attached = true;
    }

    pub(crate) fn set_identity(&self, id: &str) {
        let mut s = self.0.lock().unwrap();
        if s.identity != id {
            s.run = None;
            s.identity = id.into()
        }
    }
    pub(crate) fn enable(&self, on: bool) {
        let mut s = self.0.lock().unwrap();
        s.enabled = on;
        if !on {
            s.run = None
        }
    }
    pub(crate) fn abort(&self) {
        self.0.lock().unwrap().run = None
    }
    pub(crate) fn begin(self: &Arc<Self>) -> Option<Lease> {
        let mut s = self.0.lock().unwrap();
        if !s.enabled
            || s.run.is_some()
            || s.last.is_some_and(|t| t.elapsed() < Duration::from_secs(5))
        {
            return None;
        }
        let id = rand::random::<u64>().max(1);
        s.last = Some(Instant::now());
        s.run = Some(Run {
            id,
            frames: VecDeque::new(),
            decoded: Decode::default(),
            input_complete: false,
        });
        Some(Lease(self.clone(), id))
    }
    pub(crate) fn poll(&self, id: &mut u64, out: &mut [u8]) -> i32 {
        let mut s = self.0.lock().unwrap();
        let Some(run) = s.run.as_mut() else { return -1 };
        *id = run.id;
        let Some(frame) = run.frames.front() else {
            return if run.input_complete { -3 } else { 0 };
        };
        if frame.len() > out.len() {
            return -2;
        }
        let n = frame.len();
        out[..n].copy_from_slice(frame);
        run.frames.pop_front();
        n as i32
    }
    pub(crate) fn report(&self, id: u64, frames: u32, total_us: u64, hardware: i32) -> i32 {
        let mut s = self.0.lock().unwrap();
        let Some(r) = s.run.as_mut().filter(|r| r.id == id) else {
            return -1;
        };
        if frames < r.decoded.frames || total_us < r.decoded.total_us || frames > MAX_FRAMES as u32
        {
            return -1;
        }
        r.decoded = Decode {
            frames,
            total_us,
            hardware: match hardware {
                1 => Some(true),
                0 => Some(false),
                _ => None,
            },
        };
        0
    }
}

// All records except video are bounded JSON over the authenticated control stream.
#[derive(Serialize, Deserialize)]
struct Info {
    id: String,
    available: bool,
    busy: bool,
    nonce: Option<String>,
    decoder: bool,
}
#[derive(Serialize, Deserialize)]
struct Permit {
    port: u16,
    cookie: u64,
}
async fn send<T: Serialize>(io: &mut (impl AsyncWrite + Unpin), x: T) -> Result<()> {
    write_tcp_frame(io, 0, &serde_json::to_vec(&x)?).await
}
async fn recv<T: serde::de::DeserializeOwned>(io: &mut (impl AsyncRead + Unpin)) -> Result<T> {
    let (channel, bytes) = read_tcp_frame(io).await?;
    if channel != 0 || bytes.len() > 4096 {
        return Err(SessionError::Closed);
    }
    Ok(serde_json::from_slice(&bytes)?)
}

pub(crate) async fn serve<F: Future<Output = Option<Lease>>>(
    io: &mut TlsStream<TcpStream>,
    full: bool,
    gate: &Arc<Gate>,
    busy: bool,
    pin: Option<&str>,
    check: impl FnOnce() -> F,
) {
    let work = async {
        let mut info = {
            let mut s = gate.0.lock().unwrap();
            let busy = busy || s.run.is_some();
            let mut available = s.enabled && !busy;
            if full && available {
                if s.attempt
                    .is_some_and(|t| t.elapsed() < Duration::from_secs(2))
                {
                    available = false
                } else {
                    s.attempt = Some(Instant::now())
                }
            }
            Info {
                id: s.identity.clone(),
                available,
                busy,
                nonce: pin.map(|_| generate_nonce()),
                decoder: s.decoder_attached || cfg!(any(target_os = "android", test)),
            }
        };
        send(io, &info).await?;
        if !full || !info.available {
            return Ok(());
        }
        let proof: String = timeout(Duration::from_secs(3), recv(io))
            .await
            .map_err(|_| SessionError::Timeout)??;
        if let (Some(nonce), Some(pin)) = (info.nonce.take(), pin) {
            if !verify_pin_hmac(&nonce, pin, &proof) {
                send(io, "PIN").await?;
                return Ok(());
            }
        }
        let Some(lease) = check().await else {
            send(io, "BUSY").await?;
            return Ok(());
        };
        let run = async {
            let sock = io.get_ref().0;
            let peer = sock.peer_addr()?.ip();
            let udp = UdpSocket::bind(SocketAddr::new(sock.local_addr()?.ip(), 0)).await?;
            let permit = Permit {
                port: udp.local_addr()?.port(),
                cookie: rand::random(),
            };
            send(io, "OK").await?;
            send(io, &permit).await?;
            network::receive(io, &udp, peer, permit.cookie).await?;
            let count: usize = recv(io).await?;
            if count > MAX_FRAMES || (!info.decoder && count != 0) {
                return Err(SessionError::Closed);
            }
            let mut bytes = 0;
            let start = Instant::now();
            for _ in 0..count {
                let (channel, frame) = read_tcp_frame(io).await?;
                bytes += frame.len();
                if channel != 1
                    || frame.len() > FRAME_LIMIT
                    || bytes > MEDIA_LIMIT
                    || bytes > FRAME_LIMIT + start.elapsed().as_micros() as usize * 6
                    || !(frame.starts_with(&[0, 0, 1]) || frame.starts_with(&[0, 0, 0, 1]))
                {
                    return Err(SessionError::Closed);
                }
                lease.with(|r| {
                    if r.frames.len() < 8 {
                        r.frames.push_back(frame)
                    }
                })?;
            }
            lease.with(|r| r.input_complete = true)?;
            for _ in 0..60 {
                if lease.with(|r| r.decoded.frames as usize)? >= count {
                    break;
                }
                sleep(Duration::from_millis(20)).await
            }
            send(io, lease.with(|r| r.decoded)?).await
        };
        tokio::select! {res=run=>res,_=lease.revoked()=>Err(SessionError::Closed)}
    };
    let _ = timeout(LIMIT, work).await;
}

#[derive(Default, Deserialize)]
#[serde(default)]
struct Request {
    action: String,
    host: String,
    port: u16,
    web_port: u16,
    device_id: String,
    pin: String,
    fingerprint: String,
    max_res: String,
    run_id: u64,
}
#[derive(Default, Serialize)]
struct Report {
    summary: String,
    detail: String,
    suggested_height: Option<u32>,
    suggested_fps: Option<u32>,
    identity_mismatch: bool,
    local_only: bool,
    can_test: bool,
    requires_pin: bool,
    reachable: bool,
    verified_fingerprint: Option<String>,
}
impl Report {
    fn message(s: impl Into<String>) -> Self {
        Self {
            summary: s.into(),
            ..Self::default()
        }
    }
    fn json(&self) -> String {
        serde_json::to_string(self).unwrap()
    }
}

fn local(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v) => {
            v.is_private()
                || v.is_link_local()
                || v.is_loopback()
                || (v.octets()[0] == 100 && (64..128).contains(&v.octets()[1]))
        }
        IpAddr::V6(v) => {
            v.is_loopback()
                || v.segments()[0] & 0xfe00 == 0xfc00
                || v.segments()[0] & 0xffc0 == 0xfe80
        }
    }
}
async fn supported(addr: SocketAddr, question: Option<SocketAddr>) -> Option<(bool, Option<bool>)> {
    let started = Instant::now();
    let mut s = TcpStream::connect(addr).await.ok()?;
    let local = s.local_addr().ok()?.ip();
    s.write_all(
        format!("GET /api/v1/bootstrap HTTP/1.1\r\nHost: {addr}\r\nConnection: close\r\n\r\n")
            .as_bytes(),
    )
    .await
    .ok()?;
    let mut bytes = Vec::new();
    s.take(32768).read_to_end(&mut bytes).await.ok()?;
    if !bytes.starts_with(b"HTTP/1.1 200") && !bytes.starts_with(b"HTTP/1.0 200") {
        return None;
    }
    let start = bytes.windows(4).position(|x| x == b"\r\n\r\n")? + 4;
    let json: serde_json::Value = serde_json::from_slice(&bytes[start..]).ok()?;
    // Keep mDNS optional and inside the existing preflight deadline, even for a slow Web endpoint.
    let reply = match question {
        Some(group)
            if json["discovery_probe"] == true
                && started.elapsed() < Duration::from_millis(650) =>
        {
            timeout(
                Duration::from_millis(600),
                discovery::responds(local, group, addr.ip()),
            )
            .await
            .ok()
            .and_then(|r| r.ok())
        }
        _ => None,
    };
    Some((json["diagnostics_supported"].as_bool() == Some(true), reply))
}
fn split_frames(mut bytes: &[u8]) -> Option<Vec<&[u8]>> {
    if bytes.len() > MEDIA_LIMIT {
        return None;
    }
    let mut out = Vec::new();
    while !bytes.is_empty() {
        let n = u32::from_be_bytes(bytes.get(..4)?.try_into().ok()?) as usize;
        if n == 0 || n > FRAME_LIMIT || out.len() >= MAX_FRAMES {
            return None;
        }
        out.push(bytes.get(4..n + 4)?);
        bytes = &bytes[n + 4..];
    }
    Some(out)
}
async fn probe(req: &Request, frames: &[u8], elapsed: u64) -> Result<Report> {
    let Ok(ip) = req.host.parse::<IpAddr>() else {
        return Ok(Report::message("需要局域网 IP 地址"));
    };
    if !local(ip) || req.port == 0 {
        return Ok(Report::message("仅支持局域网目标"));
    }
    let full = req.action == "full";
    let addr = SocketAddr::new(ip, req.port);
    let web = SocketAddr::new(
        ip,
        if req.web_port == 0 {
            9980
        } else {
            req.web_port
        },
    );
    let expected = (!req.fingerprint.is_empty()).then(|| req.fingerprint.clone());
    let started = Instant::now();
    let question = (!full && ip.is_ipv4() && !ip.is_loopback())
        .then_some(SocketAddr::from(([224, 0, 0, 251], 5353)));
    let (tls, support) = tokio::join!(
        async {
            let tls = connect_tls_client(addr, expected, Duration::from_secs(2)).await;
            (tls, started.elapsed().as_millis())
        },
        timeout(Duration::from_millis(1300), supported(web, question))
    );
    let (mut io, fp) = tls.0?;
    let mut r = Report {
        summary: "连接正常".into(),
        reachable: true,
        detail: format!("TLS 握手 {} ms · 声明分辨率 {}。", tls.1, req.max_res),
        ..Report::default()
    };
    let stable = !req.device_id.is_empty()
        && !req.device_id.starts_with("manual-")
        && !req.device_id.starts_with("bonjour-")
        && req.device_id != req.host;
    let (supported, reply) = support.ok().flatten().unwrap_or_default();
    if let Some(received) = reply {
        r.detail.push_str(if received {
            "已收到目标的 AirPlay 发现回应。"
        } else {
            "直连可用，未收到目标的 AirPlay 发现回应。请在电视 Web 设置中查看网络诊断。"
        });
    }
    if !supported {
        r.detail.push_str("未发现兼容的诊断服务，仅验证连接。");
        if stable && fp.len() == 64 && fp.eq_ignore_ascii_case(&req.fingerprint) {
            r.verified_fingerprint = Some(fp)
        }
        r.local_only = true;
        r.can_test = true;
        r.detail.push_str("可单独检测本机编码。");
        if full {
            let n = split_frames(frames).unwrap_or_default().len();
            r.summary = if n > 0 && elapsed > 0 {
                format!(
                    "仅本机 720p H.264 编码 {:.1} fps",
                    n as f64 * 1e6 / elapsed as f64
                )
            } else {
                "本机编码不可用".into()
            };
        }
        return Ok(r);
    }
    let ping = Instant::now();
    write_control_msg(&mut io, &ControlMessage::DiagnosticOpen { full }).await?;
    let info: Info = recv(&mut io).await?;
    r.detail.push_str(&format!(
        "检测请求往返 {:.1} ms。",
        ping.elapsed().as_secs_f64() * 1000.
    ));
    if stable && info.id != req.device_id {
        return Ok(Report {
            identity_mismatch: true,
            ..Report::message("设备身份不匹配，请重新选择目标")
        });
    }
    if !info.id.is_empty() && fp.len() == 64 {
        r.verified_fingerprint = Some(fp)
    }
    r.can_test = info.available;
    r.requires_pin = info.nonce.is_some();
    if !info.available {
        r.summary = if info.busy {
            "目标忙碌"
        } else {
            "完整检测未开放"
        }
        .into();
        r.detail.push_str("请在接收端启用检测，空闲后重试。");
        return Ok(r);
    }
    if !full {
        r.detail.push_str(if info.decoder {
            "可检测网络与离屏解码，尚未实测。"
        } else {
            "桌面诊断端点可检测网络，暂不支持播放。"
        });
        return Ok(r);
    }
    if req.fingerprint.is_empty() || r.verified_fingerprint.is_none() {
        return Ok(Report::message("请先重新快速检测，确认接收端身份"));
    }
    let proof = if let Some(nonce) = info.nonce {
        let Ok(p) = compute_pin_hmac(&nonce, &req.pin) else {
            r.summary = "需要正确的四位投屏 PIN".into();
            r.verified_fingerprint = None;
            return Ok(r);
        };
        p
    } else {
        String::new()
    };
    send(&mut io, proof).await?;
    let reply: String = recv(&mut io).await?;
    if reply != "OK" {
        r.summary = if reply == "PIN" {
            "PIN 错误"
        } else {
            "目标忙碌或检测过于频繁"
        }
        .into();
        r.verified_fingerprint = None;
        return Ok(r);
    }
    let permit: Permit = recv(&mut io).await?;
    let net = network::measure(&mut io, permit).await?;
    let encoded = split_frames(frames).ok_or(SessionError::Closed)?;
    let fps = encoded.len() as f64 * 1e6 / elapsed.max(1) as f64;
    let count = if info.decoder { encoded.len() } else { 0 };
    send(&mut io, count).await?;
    for frame in encoded.iter().take(count) {
        write_tcp_frame(&mut io, 1, frame).await?;
        sleep(Duration::from_micros(33333.max(frame.len() as u64 / 6))).await
    }
    let decode: Decode = recv(&mut io).await?;
    if decode.frames as usize > count {
        return Err(SessionError::Closed);
    }
    let picture = if encoded.is_empty() || elapsed == 0 {
        "编码不可用".into()
    } else {
        format!("合成 720p H.264 编码 {:.1} fps", fps)
    };
    let decoder = if decode.frames == 0 {
        "无解码回报".into()
    } else {
        let kind = match decode.hardware {
            Some(true) => "硬解",
            Some(false) => "软解",
            None => "解码",
        };
        format!(
            "离屏{kind} {}/{} 帧，平均 {:.1} ms",
            decode.frames,
            count,
            decode.total_us as f64 / decode.frames as f64 / 1000.
        )
    };
    let jitter = net
        .jitter
        .map(|j| format!("{j:.2} ms"))
        .unwrap_or_else(|| "未知".into());
    r.detail=format!("TLS 往返中位数 {:.1} ms · UDP 末档有效 {:.1} Mbps · 丢包 {:.2}% · 乱序 {} · 到达抖动 {}\n{} · {}。未测屏幕显示延迟或 4K 持续性能。",net.rtt,net.mbps,net.loss,net.reordered,jitter,picture,decoder);
    // Per-frame latency includes pipelining. Only missing output is evidence
    // of incomplete decoding. This probe cannot qualify sustained UHD playback.
    let mut issues = vec![];
    if net.send_failed {
        r.detail = format!(
            "TLS 往返中位数 {:.1} ms · UDP 发送失败，带宽和丢包率未知。\n{} · {}。未测显示延迟。",
            net.rtt, picture, decoder
        );
        issues.push("UDP 无法测量")
    } else if net.loss > 1. {
        issues.push("网络丢包偏高")
    } else if net.mbps < 12. {
        issues.push("实测吞吐较低")
    }
    if fps < 30. || elapsed == 0 || encoded.len() < 30 {
        issues.push("编码供帧不足")
    }
    if count == 0 || decode.frames == 0 {
        issues.push("解码未测")
    } else if (decode.frames as usize) * 10 < count * 9 {
        issues.push("解码回报不完整")
    }
    r.summary = if issues.is_empty() {
        if req.max_res.contains("1080")
            || req.max_res.contains("2160")
            || req.max_res.contains("4K")
        {
            r.suggested_height = Some(1080);
            r.suggested_fps = Some(30);
            "检测完成，建议试用 1080p 30 fps".into()
        } else {
            "检测完成".into()
        }
    } else {
        issues.join(" · ")
    };
    Ok(r)
}

type Jobs = Mutex<HashMap<u64, tokio::sync::oneshot::Sender<()>>>;
/// Blocking bridge for desktop workers. Never run this on the application UI thread.
pub fn run_json(request: &str, frames: &[u8], elapsed_us: u64) -> String {
    static RUNS: OnceLock<Jobs> = OnceLock::new();
    let jobs = RUNS.get_or_init(Default::default);
    let Ok(req) = serde_json::from_str::<Request>(request) else {
        return Report::message("无效请求").json();
    };
    let id = req.run_id;
    match req.action.as_str() {
        "cancel" => {
            if let Some(tx) = jobs.lock().unwrap().remove(&id) {
                let _ = tx.send(());
            }
            return Report::message("检测已取消").json();
        }
        "full" | "quick" => {}
        _ => return Report::message(desktop::control(&req.action)).json(),
    }
    let (tx, rx) = tokio::sync::oneshot::channel();
    {
        let mut j = jobs.lock().unwrap();
        if id == 0 || j.contains_key(&id) || j.len() >= 8 {
            return Report::message("请稍后重试").json();
        }
        j.insert(id, tx);
    }
    let budget = if req.action == "full" {
        LIMIT.saturating_sub(Duration::from_micros(elapsed_us))
    } else {
        Duration::from_secs(2)
    };
    let result=crate::ffi::shared_runtime().block_on(async {
        tokio::select!{
            _=rx=>Report::message("检测已取消"),
            r=timeout(budget,probe(&req,frames,elapsed_us))=>match r{
                Ok(Ok(r))=>r,
                Ok(Err(SessionError::TlsUntrusted{..}))=>Report{identity_mismatch:true,..Report::message("设备证书已变更，请先核实身份")},
                Ok(Err(_))=>Report::message("检测连接中断，请检查目标是否在线或已开始投屏"),
                Err(_)=>Report::message("检测超时")
            }
        }
    });
    jobs.lock().unwrap().remove(&id);
    result.json()
}

#[cfg(test)]
mod tests;
