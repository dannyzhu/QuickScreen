//! Per-process desktop receiver. Only diagnostic records are admitted in phase 1.
//! A management listener is created on demand on loopback and expires independently.
use super::*;
use crate::tls::{build_tls_acceptor, DeviceTlsIdentity};
use mdns_sd::{ServiceDaemon, ServiceInfo};
use serde_json::json;
use std::{
    io,
    net::Ipv4Addr,
    path::PathBuf,
    sync::atomic::{AtomicBool, Ordering},
};
use tokio::{
    net::TcpListener,
    task::{JoinHandle, JoinSet},
};
const WEB: u16 = 9980;
const CONTROL: u16 = crate::DEFAULT_CONTROL_PORT;
const SERVICE: &str = "_qsdiagnostic._tcp.local.";
type Error = Box<dyn std::error::Error + Send + Sync>;

fn folder() -> io::Result<PathBuf> {
    let (key, tail) = if cfg!(windows) {
        ("LOCALAPPDATA", "QuickScreen/Receiver")
    } else if cfg!(target_os = "macos") {
        ("HOME", "Library/Application Support/QuickScreen/Receiver")
    } else {
        ("HOME", ".config/quickscreen/receiver")
    };
    let root = std::env::var_os(key)
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .ok_or(io::ErrorKind::NotFound)?;
    let path = root.join(tail);
    std::fs::create_dir_all(&path)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o700))?;
    }
    Ok(path)
}
fn route() -> io::Result<Ipv4Addr> {
    let s = std::net::UdpSocket::bind("0.0.0.0:0")?;
    s.connect("224.0.0.251:5353")?;
    if let IpAddr::V4(v) = s.local_addr()?.ip() {
        if v.is_private() || v.is_link_local() {
            return Ok(v);
        }
    }
    Err(io::ErrorKind::AddrNotAvailable.into())
}

#[derive(Default)]
struct Controller {
    remote: Option<Receiver>,
    admin: Option<JoinHandle<()>>,
    allowed: bool,
    busy: bool,
}
struct Receiver {
    ip: Ipv4Addr,
    port: u16,
    gate: Arc<Gate>,
    busy: Arc<AtomicBool>,
    daemon: ServiceDaemon,
    name: String,
    worker: JoinHandle<()>,
}
fn controller() -> &'static tokio::sync::Mutex<Controller> {
    static STATE: OnceLock<tokio::sync::Mutex<Controller>> = OnceLock::new();
    STATE.get_or_init(|| {
        let allowed = folder()
            .ok()
            .is_some_and(|p| p.join("diagnostics.enabled").is_file());
        tokio::sync::Mutex::new(Controller {
            allowed,
            ..Controller::default()
        })
    })
}
impl Controller {
    fn status(&self) -> String {
        match &self.remote {
            Some(r) => {
                let code = crate::quick_code::encode_quick_code(r.ip, r.port).unwrap_or_default();
                let mode = if self.busy {
                    "发送中，暂停检测"
                } else if self.allowed {
                    "允许网络检测"
                } else {
                    "完整检测关闭"
                };
                format!("运行中 · 仅诊断 {}:{} · {} · {}", r.ip, r.port, code, mode)
            }
            None => "已关闭".into(),
        }
    }
    fn sync(&self) {
        if let Some(r) = &self.remote {
            r.busy.store(self.busy, Ordering::Release);
            r.gate.enable(self.allowed && !self.busy);
        }
    }
    async fn stop_receiver(&mut self) {
        if let Some(r) = self.remote.take() {
            r.gate.enable(false);
            r.worker.abort();
            let _ = r.worker.await;
            let _ = r.daemon.unregister(&r.name);
            let _ = r.daemon.shutdown();
        }
    }
    async fn close_admin(&mut self) {
        if let Some(task) = self.admin.take() {
            task.abort();
            let _ = task.await;
        }
    }
    async fn open_settings(&mut self) -> io::Result<String> {
        self.close_admin().await;
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await?;
        let addr = listener.local_addr()?;
        let key = hex::encode(rand::random::<[u8; 32]>());
        let url = format!("http://{addr}/#{key}");
        self.admin = Some(tokio::spawn(async move {
            let _=timeout(Duration::from_secs(600),async{
                let mut tasks=JoinSet::new();
                loop{
                    tokio::select!{
                        _=tasks.join_next(),if !tasks.is_empty()=>{},
                        res=listener.accept()=>{
                            let Ok((mut stream,_))=res else {break};
                            if tasks.len()>=8{continue}
                            let token=key.clone();
                            tasks.spawn(async move{
                                let _=timeout(Duration::from_secs(3),manage(&mut stream,addr,&token)).await;
                            });
                        }
                    }
                }
            }).await;
        }));
        Ok(url)
    }
}
pub(super) fn control(action: &str) -> String {
    crate::ffi::shared_runtime().block_on(async {
        let mut c = controller().lock().await;
        if c.remote
            .as_ref()
            .is_some_and(|r| r.worker.is_finished() || route().ok() != Some(r.ip))
        {
            c.stop_receiver().await;
        }
        match action {
            "start" if c.remote.is_none() => match launch(c.busy, c.allowed).await {
                Ok(r) => c.remote = Some(r),
                Err(_) => {
                    return "启动失败，请检查局域网、端口 9870/9980 或 9970/10080 和配置目录".into()
                }
            },
            "start" | "status" => {}
            "busy" | "idle" => {
                c.busy = action == "busy";
                c.sync()
            }
            "stop" => {
                c.stop_receiver().await;
                c.close_admin().await;
                c.busy = false
            }
            "settings" => {
                return c
                    .open_settings()
                    .await
                    .unwrap_or_else(|_| "本机设置不可用".into())
            }
            _ => return "未知操作".into(),
        }
        c.status()
    })
}
// Do not shadow another application's wildcard listener (including a TV
// emulator relay). Use an exclusive socket and a paired fallback instead.
fn listeners(ip: Ipv4Addr, offset: u16) -> io::Result<(TcpListener, TcpListener)> {
    fn bind(ip: Ipv4Addr, port: u16) -> io::Result<TcpListener> {
        let socket = tokio::net::TcpSocket::new_v4()?;
        socket.set_reuseaddr(false)?;
        socket.bind(SocketAddr::from((ip, port)))?;
        socket.listen(32)
    }
    Ok((bind(ip, CONTROL + offset)?, bind(ip, WEB + offset)?))
}
async fn launch(sending: bool, allowed: bool) -> std::result::Result<Receiver, Error> {
    let ip = route()?;
    let dir = folder()?;
    let tls = DeviceTlsIdentity::load_or_generate(&dir.join("cert.pem"), &dir.join("key.pem"))?;
    let id = format!("qs-{}", &tls.cert_sha256[..24]);
    let acceptor = build_tls_acceptor(&tls)?;
    let (direct, web) = listeners(ip, 0).or_else(|_| listeners(ip, 100))?;
    let port = direct.local_addr()?.port();
    let web_port = web.local_addr()?.port();
    let gate = Arc::new(Gate::default());
    gate.set_identity(&id);
    gate.enable(allowed && !sending);
    let busy = Arc::new(AtomicBool::new(sending));
    let service = ServiceInfo::new(
        SERVICE,
        &format!("QuickScreen Test {}", &id[3..9]),
        &format!("{id}.local."),
        IpAddr::V4(ip),
        port,
        &[("diagnostics", "1"), ("web", web_port.to_string().as_str())][..],
    )?;
    let name = service.get_fullname().to_owned();
    let daemon = ServiceDaemon::new()?;
    if let Err(e) = daemon.register(service) {
        let _ = daemon.shutdown();
        return Err(e.into());
    }
    let g = gate.clone();
    let active = busy.clone();
    let worker = tokio::spawn(async move {
        let mut children = JoinSet::new();
        let mut monitor = tokio::time::interval(Duration::from_secs(3));
        loop {
            tokio::select! {
                _=monitor.tick()=>if route().ok()!=Some(ip){break},
                _=children.join_next(),if !children.is_empty()=>{},
                res=direct.accept()=>{
                    let Ok((s,peer))=res else{break};
                    if !local(peer.ip())||peer.ip()==ip||children.len()>=12{continue}
                    let a=acceptor.clone();
                    let g=g.clone();
                    let b=active.clone();
                    children.spawn(async move{
                        let _=s.set_nodelay(true);
                        let handshake=async {
                            let mut io=a.accept(s).await.ok()?;
                            let ControlMessage::DiagnosticOpen{full}=crate::session::read_control_msg(&mut io).await.ok()? else {return None};
                            Some((io,full))
                        };
                        if let Ok(Some((mut io,full)))=timeout(Duration::from_secs(3),handshake).await{
                            serve(&mut io,full,&g,b.load(Ordering::Acquire),None,||async{g.begin()}).await;
                        }
                    });
                },
                res=web.accept()=>{
                    let Ok((mut s,peer))=res else{break};
                    if !local(peer.ip())||peer.ip()==ip||children.len()>=12{continue}
                    let id=id.clone();
                    let b=active.load(Ordering::Acquire);
                    let enabled=g.0.lock().unwrap().enabled;
                    children.spawn(async move{
                        let _=timeout(Duration::from_secs(2),async{
                            let Ok(req)=request(&mut s).await else{return};
                            if req.lines().next()!=Some("GET /api/v1/bootstrap HTTP/1.1"){return}
                            let body=json!({"device_id":id,"room_name":"QuickScreen · 仅网络诊断","lan_ip":ip,
                                "control_port":port,"web_port":web_port,"diagnostics_supported":true,"diagnostics_v1":enabled,
                                "diagnostics_only":true,"max_res":"未提供播放","cast_state":if b {"BUSY"}else{"IDLE"}});
                            let _=respond(&mut s,"200 OK","application/json",&body.to_string()).await;
                        }).await;
                    });
                }
            }
        }
        g.enable(false);
        let mut c = controller().lock().await;
        if c.remote.as_ref().is_some_and(|r| Arc::ptr_eq(&g, &r.gate)) {
            let r = c.remote.take().unwrap();
            let _ = r.daemon.unregister(&r.name);
            let _ = r.daemon.shutdown();
        }
    });
    Ok(Receiver {
        ip,
        port,
        gate,
        busy,
        daemon,
        name,
        worker,
    })
}

async fn request(s: &mut TcpStream) -> io::Result<String> {
    let mut buf = [0u8; 8192];
    let mut n = 0;
    while n < buf.len() {
        let size = s.read(&mut buf[n..]).await?;
        if size == 0 {
            break;
        }
        n += size;
        if let Some(pos) = buf[..n].windows(4).position(|x| x == b"\r\n\r\n") {
            return String::from_utf8(buf[..pos].into())
                .map_err(|_| io::ErrorKind::InvalidData.into());
        }
    }
    Err(io::ErrorKind::InvalidData.into())
}
async fn respond(s: &mut TcpStream, code: &str, mime: &str, body: &str) -> io::Result<()> {
    let response=format!("HTTP/1.1 {code}\r\nContent-Type: {mime}; charset=utf-8\r\nCache-Control: no-store\r\nContent-Security-Policy: default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'\r\nReferrer-Policy: no-referrer\r\nX-Content-Type-Options: nosniff\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",body.len());
    s.write_all(response.as_bytes()).await
}
async fn manage(s: &mut TcpStream, addr: SocketAddr, key: &str) -> io::Result<()> {
    let req = request(s).await?;
    let mut lines = req.lines();
    let first = lines.next().unwrap_or("");
    let mut headers = HashMap::new();
    for line in lines {
        let Some((k, v)) = line.split_once(':') else {
            return Ok(());
        };
        if headers.insert(k.to_ascii_lowercase(), v.trim()).is_some() {
            return Ok(());
        }
    }
    if headers.get("host") != Some(&addr.to_string().as_str()) {
        return Ok(());
    }
    if first == "GET / HTTP/1.1" {
        return respond(s, "200 OK", "text/html", include_str!("settings.html")).await;
    }
    if headers.get("origin") != Some(&format!("http://{addr}").as_str())
        || headers.get("authorization") != Some(&format!("Bearer {key}").as_str())
    {
        return respond(s, "403 Forbidden", "text/plain", "禁止访问").await;
    }
    let body = {
        let c = &mut *controller().lock().await;
        match first {
            "POST /enable HTTP/1.1" | "POST /disable HTTP/1.1" => {
                let path = folder()?.join("diagnostics.enabled");
                let on = first.contains("/enable ");
                if on {
                    std::fs::write(path, b"1")?
                } else if let Err(e) = std::fs::remove_file(path) {
                    if e.kind() != io::ErrorKind::NotFound {
                        return Err(e);
                    }
                }
                c.allowed = on;
                c.sync();
            }
            "POST /status HTTP/1.1" => {}
            _ => return Ok(()),
        }
        json!({"status":c.status(),"enabled":c.allowed,"testing":c.remote.as_ref().is_some_and(|r|r.gate.0.lock().unwrap().run.is_some())})
    };
    respond(s, "200 OK", "application/json", &body.to_string()).await
}
