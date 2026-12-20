use super::*;

// Three bounded packet trains. Every batch carries a fresh sequence range.
// The receiver never sends a UDP reply, all measurements return over TLS.
const SIZE: usize = 1200;
const RATES: [u32; 3] = [8, 20, 40];
const TICKS: usize = 80;
const TICK_US: u64 = 10_000;
fn packets(rate: u32) -> usize {
    rate as usize * TICKS * TICK_US as usize / (SIZE * 8)
}

#[derive(Default, Serialize, Deserialize)]
pub(super) struct Sample {
    pub received: usize,
    pub jitter_us: f64,
    pub reordered: usize,
}
struct Train {
    seq: Vec<bool>,
    highest: usize,
    last: Option<Instant>,
    prev: u64,
    diff: u64,
    sample: Sample,
}
impl Train {
    fn new(n: usize) -> Self {
        Self {
            seq: vec![false; n],
            highest: 0,
            last: None,
            prev: 0,
            diff: 0,
            sample: Sample::default(),
        }
    }
    fn add(&mut self, i: usize, sent: u64, now: Instant) {
        if i >= self.seq.len() || self.seq[i] {
            return;
        }
        self.seq[i] = true;
        if i < self.highest {
            self.sample.reordered += 1
        }
        self.highest = self.highest.max(i);
        if let Some(last) = self.last {
            let gap = now.duration_since(last).as_micros() as u64;
            self.diff += gap.abs_diff(sent.saturating_sub(self.prev).min(20_000_000));
        }
        self.prev = sent;
        self.last = Some(now);
        self.sample.received += 1;
        if self.sample.received > 1 {
            self.sample.jitter_us = self.diff as f64 / (self.sample.received - 1) as f64;
        }
    }
}
pub(super) async fn receive(
    io: &mut TlsStream<TcpStream>,
    udp: &UdpSocket,
    peer: IpAddr,
    cookie: u64,
) -> Result<()> {
    for i in 0..5u8 {
        if recv::<u8>(io).await? != i {
            return Err(SessionError::Closed);
        }
        send(io, i).await?;
    }
    for (stage, rate) in RATES.into_iter().enumerate() {
        if !recv::<bool>(io).await? {
            break;
        }
        let mut train = Train::new(packets(rate));
        let mut buf = [0u8; SIZE + 1];
        send(io, true).await?;
        {
            let end = recv::<bool>(io);
            tokio::pin!(end);
            let mut final_deadline = None;
            loop {
                tokio::select! {
                    res=&mut end,if final_deadline.is_none()=>{res?; final_deadline=Some(Instant::now()+Duration::from_millis(120));},
                    _=sleep(Duration::from_millis(15)),if final_deadline.is_some()=>{},
                    p=udp.recv_from(&mut buf)=>{
                        let (size,addr)=p?;
                        if size==SIZE && addr.ip()==peer && buf[..8]==cookie.to_be_bytes() && buf[8]==stage as u8 {
                            train.add(u32::from_be_bytes(buf[9..13].try_into().unwrap()) as usize,u64::from_be_bytes(buf[13..21].try_into().unwrap()),Instant::now())
                        }
                    }
                }
                if final_deadline.is_some_and(|t| {
                    Instant::now() >= t || train.sample.received == train.seq.len()
                }) {
                    break;
                }
            }
        }
        send(io, train.sample).await?;
    }
    Ok(())
}

pub(super) struct Stats {
    pub send_failed: bool,
    pub rtt: f64,
    pub mbps: f64,
    pub loss: f64,
    pub jitter: Option<f64>,
    pub reordered: usize,
}
pub(super) async fn measure(
    io: &mut tokio_rustls::client::TlsStream<TcpStream>,
    permit: Permit,
) -> Result<Stats> {
    let mut times = [0u128; 5];
    for i in 0..5u8 {
        let now = Instant::now();
        send(io, i).await?;
        if recv::<u8>(io).await? != i {
            return Err(SessionError::Closed);
        }
        times[i as usize] = now.elapsed().as_micros()
    }
    times.sort_unstable();
    let mut stats = Stats {
        send_failed: false,
        rtt: times[2] as f64 / 1000.,
        mbps: 0.,
        loss: 0.,
        jitter: None,
        reordered: 0,
    };
    let sock = io.get_ref().0;
    let socket = UdpSocket::bind(SocketAddr::new(sock.local_addr()?.ip(), 0)).await?;
    socket
        .connect(SocketAddr::new(sock.peer_addr()?.ip(), permit.port))
        .await?;
    let mut buf = [0u8; SIZE];
    buf[..8].copy_from_slice(&permit.cookie.to_be_bytes());
    for (stage, rate) in RATES.into_iter().enumerate() {
        if stats.send_failed || stats.loss > 2. {
            send(io, false).await?;
            break;
        }
        send(io, true).await?;
        if !recv::<bool>(io).await? {
            return Err(SessionError::Closed);
        }
        let start = Instant::now();
        let count = packets(rate);
        buf[8] = stage as u8;
        let mut i = 0;
        'batch: for tick in 1..=TICKS {
            let now = Instant::now();
            while i < tick * count / TICKS {
                buf[9..13].copy_from_slice(&(i as u32).to_be_bytes());
                buf[13..21].copy_from_slice(&(start.elapsed().as_micros() as u64).to_be_bytes());
                if socket.send(&buf).await.is_err() {
                    stats.send_failed = true;
                    break 'batch;
                }
                i += 1;
            }
            sleep(Duration::from_micros(TICK_US).saturating_sub(now.elapsed())).await;
        }
        let elapsed = start.elapsed().as_secs_f64();
        send(io, true).await?;
        let sample: Sample = recv(io).await?;
        if sample.received > count {
            return Err(SessionError::Closed);
        }
        stats.mbps = sample.received as f64 * SIZE as f64 * 8. / elapsed / 1e6;
        stats.loss = 100. * (count - sample.received) as f64 / count as f64;
        stats.jitter = (sample.received > 1).then_some(sample.jitter_us / 1000.);
        stats.reordered = sample.reordered;
    }
    Ok(stats)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn dedup_reordered_and_late_packets() {
        let mut t = Train::new(5);
        for i in [0, 2, 1, 0, 1, 8, 4] {
            t.add(i, 0, Instant::now())
        }
        assert_eq!(t.sample.received, 4);
        assert_eq!(t.sample.reordered, 1);
        assert!(!t.seq[3]);
    }
    #[test]
    fn trains_fit_budget() {
        let mut total = MEDIA_LIMIT;
        for rate in RATES {
            let n = packets(rate);
            assert!(n.div_ceil(TICKS) * SIZE * 8 <= 50 * TICK_US as usize);
            total += n * SIZE;
        }
        assert!(total < 64 * FRAME_LIMIT);
    }
}
