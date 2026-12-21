//! Independent Direct audio. The ticketed TLS socket negotiates Opus, starts
//! playback immediately and remains available if the UDP path stops working.
use super::*;
use ring::aead::{Aad, LessSafeKey, Nonce, UnboundKey, CHACHA20_POLY1305};
use std::collections::VecDeque;
use tokio::time::Instant;
mod codec;
mod playout;
use codec::{Packetizer, KBPS, RATES};

const MAX_AUDIO: usize = 48000;
const OPEN_TIMEOUT: Duration = Duration::from_millis(150);
const SEND_TIMEOUT: Duration = Duration::from_millis(80);
const EXPORTER: &[u8] = b"EXPORTER-QuickScreen-Direct-Audio-v1";
type Stream = tokio_rustls::client::TlsStream<TcpStream>;

#[derive(Default, Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct AudioStats {
    pub audio_sender: Option<SocketAddr>,
    pub audio_receiver: Option<SocketAddr>,
    pub audio_transport: String,
    pub audio_codec: String,
    pub audio_sample_rate: u32,
    pub audio_target_kbps: u32,
    pub rx_audio_wire_bytes: u64,
    pub rx_audio_wire_frames: u64,
    pub audio_decode_errors: u64,
    pub audio_decode_us: u64,
    pub audio_gaps: u64,
    pub rx_audio_late: u64,
    pub rx_audio_reordered: u64,
    pub rx_audio_plc: u64,
    pub audio_jitter_us: u64,
    pub audio_jitter_buffer_ms: u64,
}
impl AudioStats {
    pub(super) fn clear_route(&mut self) {
        self.audio_sender = None;
        self.audio_receiver = None;
        self.audio_transport.clear();
        self.audio_codec.clear();
        self.audio_sample_rate = 0;
        self.audio_target_kbps = 0;
        self.audio_jitter_us = 0;
        self.audio_jitter_buffer_ms = 0;
        self.audio_decode_us = 0;
    }

    pub(super) fn record(
        &mut self,
        path: &str,
        opus: bool,
        n: usize,
        sender: SocketAddr,
        receiver: SocketAddr,
    ) {
        self.audio_sender = Some(sender);
        self.audio_receiver = Some(receiver);
        self.audio_transport.clear();
        self.audio_transport.push_str(path);
        self.audio_codec.clear();
        self.audio_codec
            .push_str(if opus { "opus" } else { "pcm16" });
        if !opus {
            self.audio_sample_rate = 48000;
            self.audio_target_kbps = 1536;
        }
        self.rx_audio_wire_frames += 1;
        self.rx_audio_wire_bytes += n as u64;
    }
}

#[derive(Debug)]
struct Record {
    id: u32,
    pts: u32,
    profile: Option<usize>,
    payload: Vec<u8>,
}
impl Record {
    fn raw(id: u32, pts: u32, pcm: &[u8]) -> Self {
        Self {
            id,
            pts,
            profile: None,
            payload: pcm.to_vec(),
        }
    }
    fn bytes(&self) -> Vec<u8> {
        let flags = self.profile.map_or(0, |p| 0x80000000 | ((p as u32) << 29));
        let mut buf = Vec::with_capacity(self.payload.len() + 28);
        buf.extend_from_slice(&(flags | self.payload.len() as u32).to_be_bytes());
        buf.extend_from_slice(&self.id.to_be_bytes());
        buf.extend_from_slice(&self.pts.to_be_bytes());
        buf.extend_from_slice(&self.payload);
        buf
    }
    fn parse(buf: &[u8]) -> Option<Self> {
        if buf.len() < 13 {
            return None;
        }
        let size = u32::from_be_bytes(buf[..4].try_into().ok()?);
        let profile = (size >> 31 == 1).then_some(((size >> 29) & 3) as usize);
        if buf.len() != 12 + (size & 0x1fffffff) as usize || (profile.is_some() && buf.len() > 1112)
        {
            return None;
        }
        Some(Self {
            id: u32::from_be_bytes(buf[4..8].try_into().ok()?),
            pts: u32::from_be_bytes(buf[8..12].try_into().ok()?),
            profile,
            payload: buf[12..].to_vec(),
        })
    }
}
fn key(bytes: [u8; 32]) -> Option<LessSafeKey> {
    UnboundKey::new(&CHACHA20_POLY1305, &bytes)
        .ok()
        .map(LessSafeKey::new)
}
fn nonce(seq: u64) -> Nonce {
    let mut bytes = [0; 12];
    bytes[4..].copy_from_slice(&seq.to_be_bytes());
    Nonce::assume_unique_for_key(bytes)
}

// A new exporter key per TLS connection, one-way datagrams with a monotonic
// counter. Feedback travels inside TLS so it never shares a nonce space.
struct Route {
    udp: UdpSocket,
    key: LessSafeKey,
    counter: u64,
    confirmed: bool,
    outstanding: VecDeque<(Instant, Vec<u8>)>,
    next_probe: Instant,
}
impl Route {
    async fn send(&mut self, bytes: &[u8]) -> bool {
        let Some(counter) = self.counter.checked_add(1) else {
            return false;
        };
        self.counter = counter;
        let mut data = bytes.to_vec();
        if self
            .key
            .seal_in_place_append_tag(nonce(counter), Aad::empty(), &mut data)
            .is_err()
        {
            return false;
        }
        data.extend_from_slice(&counter.to_be_bytes());
        self.udp.send(&data).await.is_ok()
    }
    async fn update(&mut self, tls: &mut Stream) -> std::io::Result<()> {
        loop {
            tokio::select! {
                biased;
                result=tls.read_u8()=>{
                    let ack=result?;
                    if ack==0 { self.confirmed=true; }
                    else if let Some(i)=self.outstanding.iter().position(|(_,b)|ack_id(b)==ack){
                        self.outstanding.drain(..=i);
                    }
                }
                _=std::future::ready(())=>break,
            }
        }
        if self
            .outstanding
            .front()
            .is_some_and(|(t, _)| t.elapsed() >= Duration::from_millis(45))
            || self.outstanding.len() >= 16
        {
            self.confirmed = false;
            self.next_probe = Instant::now() + Duration::from_secs(2);
        }
        if !self.confirmed {
            // Backfill the short unacknowledged tail. The receiver discards
            // duplicates and never waits for retransmissions beyond its budget.
            for (_, record) in self.outstanding.drain(..) {
                tls.write_all(&record).await?;
            }
            if Instant::now() >= self.next_probe {
                self.next_probe = Instant::now() + Duration::from_secs(2);
                self.send(&[]).await;
            }
        }
        Ok(())
    }
}

struct Link {
    tls: Stream,
    udp: Option<Route>,
    codec: Option<Packetizer>,
}
impl Link {
    async fn send(&mut self, id: u32, pts: u32, pcm: &[u8]) -> Option<Vec<usize>> {
        let records = match self.codec.as_mut() {
            Some(codec) if pcm.len() % 4 == 0 => codec.push(id, pts, pcm)?,
            _ => vec![Record::raw(id, pts, pcm)],
        };
        let mut sizes = Vec::with_capacity(records.len());
        if let Some(route) = self.udp.as_mut() {
            route.update(&mut self.tls).await.ok()?;
        }
        for record in records {
            let bytes = record.bytes();
            if let Some(route) = self.udp.as_mut() {
                if route.confirmed && record.profile.is_some() {
                    if route.send(&bytes).await {
                        sizes.push(bytes.len() + 24);
                        route.outstanding.push_back((Instant::now(), bytes));
                        continue;
                    }
                    route.confirmed = false;
                    route.update(&mut self.tls).await.ok()?;
                }
            }
            self.tls.write_all(&bytes).await.ok()?;
            sizes.push(bytes.len());
        }
        self.tls.flush().await.ok()?;
        Some(sizes)
    }
}
pub(super) struct AudioChannel {
    address: SocketAddr,
    ticket: String,
    link: Option<Box<Link>>,
    retry_after: Instant,
    hz: u32,
}
impl AudioChannel {
    pub(super) fn new(address: SocketAddr, ticket: String) -> Self {
        Self {
            address,
            ticket,
            link: None,
            retry_after: Instant::now(),
            hz: 24000,
        }
    }
    pub(super) fn disconnect(&mut self) {
        self.link = None;
        self.retry_after = Instant::now();
    }
    pub(super) fn set_quality(&mut self, hz: u32) {
        if self.hz != hz {
            if let Some(codec) = self.link.as_mut().and_then(|link| link.codec.as_mut()) {
                if !codec.change_profile(hz) {
                    return;
                }
            }
            self.hz = hz;
        }
    }
    async fn connect(&mut self, fingerprint: &str) -> Result<Box<Link>, SessionError> {
        if fingerprint.is_empty() {
            return Err(SessionError::Closed);
        }
        let (mut tls, _) =
            connect_tls_client(self.address, Some(fingerprint.to_owned()), OPEN_TIMEOUT).await?;
        let codec = Packetizer::new(self.hz);
        write_control_msg(
            &mut tls,
            &ControlMessage::AudioOpen {
                ticket: self.ticket.clone(),
                opus_10ms: codec.is_some(),
            },
        )
        .await?;
        let ControlMessage::AudioReady {
            opus_10ms,
            udp_port,
        } = read_control_msg(&mut tls).await?
        else {
            return Err(SessionError::Closed);
        };
        let codec = codec.filter(|_| opus_10ms);
        let udp_port = udp_port.filter(|_| codec.is_some());
        let udp = async {
            let mut dest = self.address;
            dest.set_port(udp_port?);
            let mut addr = tls.get_ref().0.local_addr().ok()?;
            addr.set_port(0);
            let key = key(tls
                .get_ref()
                .1
                .export_keying_material([0; 32], EXPORTER, None)
                .ok()?)?;
            let udp = UdpSocket::bind(addr).await.ok()?;
            udp.connect(dest).await.ok()?;
            Some(Route {
                udp,
                key,
                counter: 0,
                confirmed: false,
                outstanding: VecDeque::new(),
                next_probe: Instant::now(),
            })
        }
        .await;
        Ok(Box::new(Link { tls, udp, codec }))
    }
    pub(super) async fn send(
        &mut self,
        fingerprint: &str,
        id: u32,
        pts: u32,
        pcm: &[u8],
    ) -> Option<Vec<usize>> {
        if pcm.is_empty() || pcm.len() > MAX_AUDIO || Instant::now() < self.retry_after {
            return None;
        }
        let mut link = match self.link.take() {
            Some(link) => link,
            None => match timeout(OPEN_TIMEOUT, self.connect(fingerprint)).await {
                Ok(Ok(link)) => link,
                _ => {
                    self.retry_after = Instant::now() + Duration::from_millis(500);
                    return None;
                }
            },
        };
        // A cancelled TLS write must discard the stream.
        let sent = timeout(SEND_TIMEOUT, link.send(id, pts, pcm))
            .await
            .ok()??;
        self.link = Some(link);
        Some(sent)
    }
}

pub(super) async fn receive(
    mut stream: ServerTlsStream<TcpStream>,
    ticket: String,
    opus_10ms: bool,
    peer: String,
    state: Arc<Mutex<ServerState>>,
    events: broadcast::Sender<ReceiverEvent>,
    mut shutdown: watch::Receiver<bool>,
) -> Result<(), SessionError> {
    let (cancel, mut cancelled) = oneshot::channel();
    let owner = {
        let mut guard = state.lock().await;
        let active = guard.active.as_mut().ok_or(SessionError::Closed)?;
        let SessionPhase::Active { conn_id } = active.phase else {
            return Err(SessionError::Closed);
        };
        if !active.audio_enabled
            || active.client_ip != peer
            || !bool::from(active.audio_ticket.as_bytes().ct_eq(ticket.as_bytes()))
        {
            return Err(SessionError::Closed);
        }
        active.audio_cancel = Some(cancel);
        active.audio.clear_route();
        conn_id
    };
    let tcp_peer = stream.get_ref().0.peer_addr()?;
    let tcp_local = stream.get_ref().0.local_addr()?;
    let mut playout = playout::Playout::new(opus_10ms);
    let negotiated = playout.decoder.is_some();
    let mut route = async {
        if !negotiated {
            return None;
        }
        let mut local = tcp_local;
        local.set_port(0);
        let ip = tcp_peer.ip();
        let key = key(stream
            .get_ref()
            .1
            .export_keying_material([0; 32], EXPORTER, None)
            .ok()?)?;
        let socket = UdpSocket::bind(local).await.ok()?;
        Some(Incoming {
            local: socket.local_addr().ok()?,
            socket,
            ip,
            key,
            newest: 0,
            seen: 0,
        })
    }
    .await;
    let udp_port = route.as_ref().map(|r| r.local.port());
    write_control_msg(
        &mut stream,
        &ControlMessage::AudioReady {
            opus_10ms: negotiated,
            udp_port,
        },
    )
    .await?;
    let (mut reader, mut writer) = tokio::io::split(stream);
    // Feedback is best effort. A stalled TLS writer must never delay UDP.
    let (tx, mut rx) = mpsc::channel::<u8>(16);
    let feedback = async {
        while let Some(ack) = rx.recv().await {
            writer.write_u8(ack).await?;
            writer.flush().await?;
        }
        Ok::<_, SessionError>(())
    };
    tokio::pin!(feedback);
    let mut probe = false;
    let mut started = false;
    loop {
        // Keep the same read_exact future alive across all datagram and timer wakes.
        let read = read_record(&mut reader);
        tokio::pin!(read);
        loop {
            let due = playout.deadline();
            let record = tokio::select! {
                biased;
                _=&mut cancelled=>return Ok(()),
                _=shutdown.changed()=>return Ok(()),
                result=&mut feedback=>return result,
                result=&mut read=>{
                    let r=result?;
                    if r.profile.is_some()&&!negotiated{return Err(SessionError::Closed);}
                    started=true;
                    if probe {let _=tx.try_send(0);probe=false;}
                    Some(("tls",tcp_peer,tcp_local,r))
                },
                _=async{match due {Some(t)=>tokio::time::sleep_until(t).await,None=>std::future::pending().await}}=>None,
                datagram=async{match &mut route {Some(r)=>r.read().await,None=>std::future::pending().await}}=>{
                    match datagram{
                        Ok(Some((_,_,bytes))) if bytes.is_empty()=>{
                            if started {let _=tx.try_send(0);} else {probe=true;}
                            continue;
                        },
                        Ok(Some((source,destination,bytes)))=>{
                            let Some(r)=Record::parse(&bytes).filter(|r|r.profile.is_some()) else {continue;};
                            if r.id%2==0 {let _=tx.try_send(ack_id(&bytes));}
                            Some(("udp",source,destination,r))
                        },
                        Ok(None)=>continue,
                        Err(_)=>{route=None;continue;}
                    }
                },
            };
            let mut guard = state.lock().await;
            let active = guard.active.as_mut().ok_or(SessionError::Closed)?;
            if !matches!(active.phase,SessionPhase::Active{conn_id} if conn_id==owner)
                || !matches!(
                    cancelled.try_recv(),
                    Err(oneshot::error::TryRecvError::Empty)
                )
                || !active.audio_enabled
            {
                return Ok(());
            }
            let now = Instant::now();
            let tls = matches!(record, Some(("tls", ..)));
            if let Some((path, source, destination, r)) = record {
                active.audio.record(
                    path,
                    r.profile.is_some(),
                    r.payload.len(),
                    source,
                    destination,
                );
                if let Some(i) = r.profile {
                    active.audio.audio_sample_rate = RATES[i];
                    active.audio.audio_target_kbps = KBPS[i];
                }
                active.rx_packets += 1;
                playout.insert(r, now, &mut active.audio);
            }
            while let Some((frame_id, pts_ms, data)) = playout.pop(now, &mut active.audio) {
                active.rx_audio_bytes += data.len() as u64;
                active.rx_audio_frames += 1;
                let _ = events.send(ReceiverEvent::AudioFrame(AssembledFrame {
                    pkt_type: PacketType::Audio,
                    frame_id,
                    pts_ms,
                    data,
                    encoder: EncoderKind::Unknown,
                    is_codec_config: false,
                    is_keyframe: false,
                }));
            }
            if tls {
                break;
            }
        }
    }
}
fn ack_id(bytes: &[u8]) -> u8 {
    (u32::from_be_bytes(bytes[4..8].try_into().unwrap()) % 255 + 1) as u8
}

struct Incoming {
    local: SocketAddr,
    socket: UdpSocket,
    ip: IpAddr,
    key: LessSafeKey,
    newest: u64,
    seen: u64,
}
impl Incoming {
    async fn read(&mut self) -> std::io::Result<Option<(SocketAddr, SocketAddr, Vec<u8>)>> {
        let mut buf = [0u8; 1200];
        let (n, addr) = self.socket.recv_from(&mut buf).await?;
        if addr.ip() != self.ip || !(24..1200).contains(&n) {
            return Ok(None);
        }
        let seq = u64::from_be_bytes(buf[n - 8..n].try_into().unwrap());
        let behind = self.newest.saturating_sub(seq);
        if behind >= 64 || (seq <= self.newest && self.seen & (1 << behind) != 0) {
            return Ok(None);
        }
        let Ok(data) = self
            .key
            .open_in_place(nonce(seq), Aad::empty(), &mut buf[..n - 8])
        else {
            return Ok(None);
        };
        if seq > self.newest {
            self.seen = if seq - self.newest >= 64 {
                0
            } else {
                self.seen << (seq - self.newest)
            };
            self.newest = seq;
        }
        self.seen |= 1 << behind;
        Ok(Some((addr, self.local, data.to_vec())))
    }
}

async fn read_record(stream: &mut (impl AsyncRead + Unpin)) -> Result<Record, SessionError> {
    let size = stream.read_u32().await?;
    let len = (size & 0x1fffffff) as usize;
    if !(1..=MAX_AUDIO).contains(&len) {
        return Err(SessionError::FrameTooLarge(len));
    }
    let mut buf = vec![0; 12 + len];
    buf[..4].copy_from_slice(&size.to_be_bytes());
    stream.read_exact(&mut buf[4..]).await?;
    Record::parse(&buf).ok_or(SessionError::Closed)
}

#[cfg(test)]
mod tests;
