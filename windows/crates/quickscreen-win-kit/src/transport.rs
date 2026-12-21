use std::net::SocketAddr;
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use quickscreen_core::session::{
    SenderClient, SenderConfig, SenderEvent, SessionError, TransportMode, WelcomeInfo,
};
use tokio::sync::Mutex;
use tokio::task::JoinHandle;

use crate::cert_store::{CertTrustVerificationResult, TrustedDeviceCertStore};
use crate::models::{CastMode, DiscoveredDevice, StreamQualityTier, VideoCodec};
use crate::traits::{
    CastHandshakeRequest, CastTransport, DisconnectReason, EncodedAudioPacket, EncodedVideoFrame,
    HandshakeOutcome, SessionResumeOk, SessionWelcome, TransportError, TransportEvent,
    DirectVideoProfile, TransportEventCallback,
};

struct PendingPinContext {
    device: DiscoveredDevice,
    request: CastHandshakeRequest,
    event_handler: TransportEventCallback,
    pinned_cert_sha256: String,
}

struct ActiveConnection {
    client: Arc<SenderClient>,
    tasks: Vec<JoinHandle<()>>,
}

struct TransportState {
    active: Option<ActiveConnection>,
    pending_pin: Option<PendingPinContext>,
    last_event_handler: Option<TransportEventCallback>,
}

/// Real Windows transport wrapping `quickscreen_core::session::SenderClient`
/// with `platform = "windows"`, TOFU certificate verification, PIN challenge+retry,
/// 2s RTT ping telemetry, and `SenderEvent` forwarding.
pub struct CoreSenderTransport {
    cert_store: Arc<TrustedDeviceCertStore>,
    state: Mutex<TransportState>,
    audio_frame_seq: AtomicU32,
    ping_interval: Duration,
    connect_timeout: Duration,
    udp_probe_timeout: Duration,
    force_tcp_fallback: bool,
}

impl CoreSenderTransport {
    pub fn new(cert_store: Arc<TrustedDeviceCertStore>) -> Self {
        Self {
            cert_store,
            state: Mutex::new(TransportState {
                active: None,
                pending_pin: None,
                last_event_handler: None,
            }),
            audio_frame_seq: AtomicU32::new(1),
            ping_interval: Duration::from_secs(2),
            connect_timeout: Duration::from_secs(5),
            udp_probe_timeout: Duration::from_millis(500),
            force_tcp_fallback: false,
        }
    }

    pub fn with_options(
        cert_store: Arc<TrustedDeviceCertStore>,
        ping_interval: Duration,
        connect_timeout: Duration,
        udp_probe_timeout: Duration,
        force_tcp_fallback: bool,
    ) -> Self {
        Self {
            cert_store,
            state: Mutex::new(TransportState {
                active: None,
                pending_pin: None,
                last_event_handler: None,
            }),
            audio_frame_seq: AtomicU32::new(1),
            ping_interval,
            connect_timeout,
            udp_probe_timeout,
            force_tcp_fallback,
        }
    }

    async fn resolve_addr(device: &DiscoveredDevice) -> Result<SocketAddr, TransportError> {
        let host = device.host.trim();
        if let Ok(sock) = format!("{host}:{}", device.port).parse::<SocketAddr>() {
            return Ok(sock);
        }
        let mut addrs = tokio::net::lookup_host((host, device.port))
            .await
            .map_err(|e| TransportError::ConnectionFailed(e.to_string()))?;
        addrs
            .next()
            .ok_or_else(|| TransportError::ConnectionFailed(format!("无法解析地址 {host}")))
    }

    fn build_sender_config(
        &self,
        request: &CastHandshakeRequest,
        pin: Option<String>,
        expected_cert: Option<String>,
    ) -> SenderConfig {
        SenderConfig {
            client_id: request.client_id.clone(),
            client_name: request.client_name.clone(),
            platform: "windows".to_string(),
            supported_codecs: request
                .supported_codecs
                .iter()
                .map(|c| c.as_str().to_string())
                .collect(),
            desired_mode: request.desired_mode.into(),
            width: request.width,
            height: request.height,
            fps: request.fps,
            audio_enabled: request.audio_enabled,
            pin,
            udp_probe_timeout: self.udp_probe_timeout,
            force_tcp_fallback: self.force_tcp_fallback,
            expected_server_cert_sha256: expected_cert,
            connect_timeout: self.connect_timeout,
        }
    }

    fn verify_tofu(
        &self,
        device: &DiscoveredDevice,
        observed_sha256: &str,
    ) -> Result<(), TransportError> {
        if observed_sha256.trim().is_empty() {
            return Ok(());
        }
        match self
            .cert_store
            .verify_or_trust_device(device, observed_sha256)
        {
            CertTrustVerificationResult::FirstTrust | CertTrustVerificationResult::Trusted => {
                Ok(())
            }
            CertTrustVerificationResult::Mismatch { expected, actual } => {
                Err(TransportError::UntrustedDeviceIdentity {
                    device_id: device.id.clone(),
                    expected_fingerprint: expected,
                    actual_fingerprint: actual,
                })
            }
        }
    }

    fn map_welcome(info: &WelcomeInfo) -> SessionWelcome {
        SessionWelcome {
            session_id: info.session_id.clone(),
            session_token: info.session_token.clone(),
            selected_codec: VideoCodec::from_wire(&info.selected_codec).unwrap_or(VideoCodec::H264),
            udp_media_port: info.udp_media_port,
            initial_bitrate_kbps: info.initial_bitrate_kbps,
            grace_period_seconds: info.grace_period_sec,
        }
    }

    fn transport_mode_label(mode: TransportMode) -> String {
        match mode {
            TransportMode::Udp => "udp".to_string(),
            TransportMode::TcpFallback => "tcp_fallback".to_string(),
        }
    }

    async fn teardown_active_locked(guard: &mut TransportState, reason: Option<DisconnectReason>) {
        if let Some(conn) = guard.active.take() {
            for t in conn.tasks {
                t.abort();
            }
            if let Some(reason) = reason {
                let _ = conn.client.send_bye_and_shutdown(reason.as_str()).await;
            } else {
                conn.client.shutdown_abruptly();
            }
        }
    }

    fn install_client(
        &self,
        guard: &mut TransportState,
        client: SenderClient,
        event_handler: TransportEventCallback,
    ) {
        let mode_label = Self::transport_mode_label(client.transport_mode());
        let mut rx = client.subscribe_events();
        let client = Arc::new(client);

        (event_handler)(TransportEvent::TransportModeChanged(mode_label));

        let ev_handler_for_events = Arc::clone(&event_handler);
        let event_task = tokio::spawn(async move {
            loop {
                match rx.recv().await {
                    Ok(SenderEvent::ForceIdrRequested) => {
                        (ev_handler_for_events)(TransportEvent::ForceKeyFrameRequested);
                    }
                    Ok(SenderEvent::BitrateHint { target_kbps }) => {
                        (ev_handler_for_events)(TransportEvent::BitrateHint { target_kbps });
                    }
                    Ok(SenderEvent::Preempted { by_client_name }) => {
                        (ev_handler_for_events)(TransportEvent::Preempted { by_client_name });
                        break;
                    }
                    Ok(SenderEvent::TerminatedByHost { reason }) => {
                        (ev_handler_for_events)(TransportEvent::TerminatedByHost { reason });
                        break;
                    }
                    Ok(SenderEvent::Disconnected) => {
                        (ev_handler_for_events)(TransportEvent::ConnectionDropped);
                        break;
                    }
                    Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => continue,
                    Err(tokio::sync::broadcast::error::RecvError::Closed) => break,
                }
            }
        });

        let ping_client = Arc::downgrade(&client);
        let ping_handler = Arc::clone(&event_handler);
        let ping_interval = self.ping_interval;
        let ping_task = tokio::spawn(async move {
            let mut ticker = tokio::time::interval(ping_interval);
            ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
            loop {
                ticker.tick().await;
                let Some(active_client) = ping_client.upgrade() else {
                    break;
                };
                match active_client.ping().await {
                    Ok(rtt_us) => {
                        let rtt_ms = (rtt_us as f64) / 1000.0;
                        (ping_handler)(TransportEvent::RttUpdated { rtt_ms });
                    }
                    Err(SessionError::Closed) => break,
                    Err(_) => {}
                }
            }
        });

        guard.last_event_handler = Some(event_handler);
        guard.active = Some(ActiveConnection {
            client,
            tasks: vec![event_task, ping_task],
        });
    }

    /// Test helper to abruptly drop the active TCP/UDP connection without sending BYE,
    /// triggering the receiver's reconnect grace window and sender `ConnectionDropped`.
    pub async fn drop_connection_abruptly_for_test(&self) {
        let handler = {
            let mut guard = self.state.lock().await;
            Self::teardown_active_locked(&mut guard, None).await;
            guard.last_event_handler.clone()
        };
        if let Some(handler) = handler {
            (handler)(TransportEvent::ConnectionDropped);
        }
    }
}

#[async_trait]
impl CastTransport for CoreSenderTransport {
    async fn connect(
        &self,
        device: &DiscoveredDevice,
        request: &CastHandshakeRequest,
        event_handler: TransportEventCallback,
    ) -> Result<HandshakeOutcome, TransportError> {
        {
            let mut guard = self.state.lock().await;
            guard.pending_pin = None;
            Self::teardown_active_locked(&mut guard, Some(DisconnectReason::UserDisconnect)).await;
        }

        let addr = Self::resolve_addr(device).await?;
        let expected_cert = self.cert_store.expected_fingerprint_for_device(device);
        let config = self.build_sender_config(request, None, expected_cert.clone());

        match SenderClient::connect(addr, config).await {
            Ok(client) => {
                if let Err(err) = self.verify_tofu(device, client.server_cert_sha256()) {
                    let _ = client.bye("untrusted_cert").await;
                    return Err(err);
                }
                let welcome = Self::map_welcome(client.welcome());
                let mut guard = self.state.lock().await;
                self.install_client(&mut guard, client, event_handler);
                Ok(HandshakeOutcome::Welcome(welcome))
            }
            Err(SessionError::PinRequired {
                challenge_nonce,
                server_cert_sha256,
            }) => {
                self.verify_tofu(device, &server_cert_sha256)?;
                let mut guard = self.state.lock().await;
                guard.pending_pin = Some(PendingPinContext {
                    device: device.clone(),
                    request: request.clone(),
                    event_handler,
                    pinned_cert_sha256: server_cert_sha256,
                });
                Ok(HandshakeOutcome::PinChallenge {
                    nonce: challenge_nonce,
                })
            }
            Err(SessionError::TlsUntrusted { server_cert_sha256 }) => {
                Err(TransportError::UntrustedDeviceIdentity {
                    device_id: device.id.clone(),
                    expected_fingerprint: expected_cert.unwrap_or_default(),
                    actual_fingerprint: server_cert_sha256,
                })
            }
            Err(SessionError::Rejected {
                code,
                current_caster,
                server_cert_sha256,
                ..
            }) => {
                self.verify_tofu(device, &server_cert_sha256)?;
                Ok(HandshakeOutcome::Rejected {
                    code,
                    current_caster,
                })
            }
            Err(SessionError::Timeout) => {
                Err(TransportError::ConnectionFailed("连接超时".to_string()))
            }
            Err(err) => Err(TransportError::ConnectionFailed(err.to_string())),
        }
    }

    async fn submit_pin(&self, pin: &str) -> Result<SessionWelcome, TransportError> {
        let (device, request, event_handler, pinned_cert) = {
            let guard = self.state.lock().await;
            let ctx = guard
                .pending_pin
                .as_ref()
                .ok_or_else(|| TransportError::ProtocolError("当前没有待验证的 PIN 会话".into()))?;
            (
                ctx.device.clone(),
                ctx.request.clone(),
                Arc::clone(&ctx.event_handler),
                ctx.pinned_cert_sha256.clone(),
            )
        };

        let addr = Self::resolve_addr(&device).await?;
        let expected_cert = if pinned_cert.is_empty() {
            self.cert_store.expected_fingerprint_for_device(&device)
        } else {
            Some(pinned_cert)
        };
        let config =
            self.build_sender_config(&request, Some(pin.trim().to_string()), expected_cert.clone());

        match SenderClient::connect(addr, config).await {
            Ok(client) => {
                if let Err(err) = self.verify_tofu(&device, client.server_cert_sha256()) {
                    let _ = client.bye("untrusted_cert").await;
                    return Err(err);
                }
                let welcome = Self::map_welcome(client.welcome());
                let mut guard = self.state.lock().await;
                guard.pending_pin = None;
                self.install_client(&mut guard, client, event_handler);
                Ok(welcome)
            }
            Err(SessionError::InvalidPinFormat) => Err(TransportError::InvalidPin),
            Err(SessionError::Rejected {
                code,
                current_caster,
                ..
            }) => {
                let upper = code.to_ascii_uppercase();
                if upper.contains("PIN") || upper.contains("AUTH") {
                    Err(TransportError::InvalidPin)
                } else if upper == "BUSY_LOCKED" {
                    Err(TransportError::BusyLocked { current_caster })
                } else {
                    Err(TransportError::ConnectionFailed(format!("连接被拒绝（{code}）")))
                }
            }
            Err(SessionError::TlsUntrusted { server_cert_sha256 }) => {
                Err(TransportError::UntrustedDeviceIdentity {
                    device_id: device.id,
                    expected_fingerprint: expected_cert.unwrap_or_default(),
                    actual_fingerprint: server_cert_sha256,
                })
            }
            Err(err) => Err(TransportError::ConnectionFailed(err.to_string())),
        }
    }

    async fn resume_session(
        &self,
        device: &DiscoveredDevice,
        session_id: &str,
        session_token: &str,
    ) -> Result<SessionResumeOk, TransportError> {
        let event_handler = {
            let mut guard = self.state.lock().await;
            Self::teardown_active_locked(&mut guard, None).await;
            guard.last_event_handler.clone().unwrap_or_else(|| {
                Arc::new(|_| {}) as TransportEventCallback
            })
        };

        let addr = Self::resolve_addr(device).await?;
        let expected_cert = self.cert_store.expected_fingerprint_for_device(device);

        match SenderClient::resume_with_options(
            addr,
            session_id.to_string(),
            session_token.to_string(),
            self.force_tcp_fallback,
            self.udp_probe_timeout,
            expected_cert.clone(),
            self.connect_timeout,
        )
        .await
        {
            Ok(client) => {
                if let Err(err) = self.verify_tofu(device, client.server_cert_sha256()) {
                    let _ = client.bye("untrusted_cert").await;
                    return Err(err);
                }
                let udp_media_port = client.welcome().udp_media_port;
                let mut guard = self.state.lock().await;
                self.install_client(&mut guard, client, event_handler);
                Ok(SessionResumeOk { udp_media_port })
            }
            Err(SessionError::TlsUntrusted { server_cert_sha256 }) => {
                Err(TransportError::UntrustedDeviceIdentity {
                    device_id: device.id.clone(),
                    expected_fingerprint: expected_cert.unwrap_or_default(),
                    actual_fingerprint: server_cert_sha256,
                })
            }
            Err(SessionError::Rejected { code, reason, .. }) => Err(
                TransportError::ConnectionFailed(format!("{code}: {reason}")),
            ),
            Err(err) => Err(TransportError::ConnectionFailed(err.to_string())),
        }
    }

    async fn send_switch_mode(
        &self,
        mode: CastMode,
        width: u32,
        height: u32,
        fps: u32,
    ) -> Result<(), TransportError> {
        let client = {
            let guard = self.state.lock().await;
            guard
                .active
                .as_ref()
                .map(|c| Arc::clone(&c.client))
                .ok_or(TransportError::ConnectionLost)?
        };
        client
            .switch_mode(mode.into(), width, height, fps)
            .await
            .map_err(|_| TransportError::ConnectionLost)
    }

    async fn send_set_audio(&self, enabled: bool) -> Result<(), TransportError> {
        let client = {
            let guard = self.state.lock().await;
            guard
                .active
                .as_ref()
                .map(|c| Arc::clone(&c.client))
                .ok_or(TransportError::ConnectionLost)?
        };
        client
            .set_audio(enabled)
            .await
            .map_err(|_| TransportError::ConnectionLost)
    }

    async fn select_display(&self, session_id: &str, id: &str) -> Result<(), TransportError> {
        let client = self
            .state
            .lock()
            .await
            .active
            .as_ref()
            .filter(|c| c.client.welcome().session_id == session_id)
            .map(|c| c.client.clone())
            .ok_or(TransportError::ConnectionLost)?;
        client
            .select_display(id)
            .await
            .map_err(|e| TransportError::ProtocolError(e.to_string()))
    }

    async fn display_state(
        &self,
        session_id: &str,
    ) -> Option<quickscreen_core::session::DisplayState> {
        self.state
            .lock()
            .await
            .active
            .as_ref()
            .filter(|c| c.client.welcome().session_id == session_id)
            .and_then(|c| c.client.display_state())
    }

    async fn set_audio_quality(&self, session_id: &str, hz: u32) {
        let client = self.state.lock().await.active.as_ref()
            .filter(|c| c.client.welcome().session_id == session_id)
            .map(|c| Arc::clone(&c.client));
        if let Some(client) = client {
            client.set_audio_quality(hz).await;
        }
    }

    async fn send_video_profile(&self, session_id: &str, profile: DirectVideoProfile) {
        let client = self.state.lock().await.active.as_ref()
            .filter(|c| c.client.welcome().session_id == session_id)
            .map(|c| Arc::clone(&c.client));
        if let Some(client) = client {
            let quality = match profile.tier {
                StreamQualityTier::Smooth => "smooth",
                StreamQualityTier::High => "hd",
                StreamQualityTier::Ultra => "original",
            };
            // Optional control message. Old receivers do not negotiate it.
            let _ = client.set_video_profile(quality, profile.bitrate_mode, profile.target_kbps, profile.fps).await;
        }
    }

    async fn send_video_frame(&self, frame: &EncodedVideoFrame) {
        let client = {
            let guard = self.state.lock().await;
            guard.active.as_ref().map(|c| Arc::clone(&c.client))
        };
        if let Some(client) = client {
            let mut timing = frame.timing;
            if let Some(encoded) = frame.encoded_at {
                timing.queue_us = encoded.elapsed().as_micros() as u64;
            }
            let _ = client
                .send_timed_video(
                    frame.frame_id,
                    frame.pts_ms,
                    frame.is_keyframe,
                    frame.is_codec_config,
                    frame.encoder,
                    timing,
                    &frame.annex_b_data,
                )
                .await;
        }
    }

    async fn send_audio_packet(&self, packet: &EncodedAudioPacket) {
        let client = {
            let guard = self.state.lock().await;
            guard.active.as_ref().map(|c| Arc::clone(&c.client))
        };
        if let Some(client) = client {
            let seq = self.audio_frame_seq.fetch_add(1, Ordering::Relaxed);
            let _ = client
                .send_audio_frame(seq, packet.pts_ms, &packet.payload)
                .await;
        }
    }

    async fn disconnect(&self, reason: DisconnectReason) {
        let mut guard = self.state.lock().await;
        guard.pending_pin = None;
        Self::teardown_active_locked(&mut guard, Some(reason)).await;
    }
}
