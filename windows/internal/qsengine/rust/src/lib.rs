//! MyGo Rust native module implementing `quickscreen/internal/qsengine.Engine`.
//! Bridges the native MyGo desktop UI directly to `quickscreen-win-kit` and `quickscreen-win-sys`.

mod mygo;
mod quality;

use mygo::*;
use quickscreen_win_kit::{
    AppCoordinator, CastController, CastControllerConfig, CastMode, CoreSenderTransport,
    DeviceDiscoveryRegistry, DiscoveredDevice, FavoritesStore, MirrorAspectMode,
    MirrorResolutionPreset, QuickConnectResult, QuickScreenDefaults, SessionMediaClock,
    StreamQualityTier, TrustedDeviceCertStore, UiAppStateSnapshot, VirtualDisplayPreset,
};
use quickscreen_win_sys::{
    recover_stale_mute_on_startup, run_mute_watchdog as sys_run_mute_watchdog,
    PlatformSystemBackends,
};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::runtime::{Builder as RuntimeBuilder, Runtime};
use tokio::sync::broadcast::error::RecvError;

const OFFLINE_FAVORITE_PROBE_INTERVAL: Duration = Duration::from_secs(5);

pub fn make_engine() -> Result<Arc<dyn Engine>, Error> {
    let rt = RuntimeBuilder::new_multi_thread()
        .worker_threads(4)
        .enable_all()
        .thread_name("qsengine-rt")
        .build()
        .map_err(|err| Error::other(format!("tokio runtime init failed: {err}")))?;

    Ok(Arc::new(NativeEngine {
        rt,
        coordinator: Mutex::new(None),
        app_version: Mutex::new(String::new()),
        stopped: Arc::new(AtomicBool::new(false)),
    }))
}

struct NativeEngine {
    rt: Runtime,
    coordinator: Mutex<Option<Arc<AppCoordinator>>>,
    app_version: Mutex<String>,
    stopped: Arc<AtomicBool>,
}

impl NativeEngine {
    fn coord(&self) -> Result<Arc<AppCoordinator>, Error> {
        self.coordinator
            .lock()
            .unwrap()
            .clone()
            .ok_or_else(|| Error::other("QuickScreen engine not started"))
    }

    fn version_override(&self) -> String {
        self.app_version.lock().unwrap().clone()
    }

    fn snapshot_json(&self, coord: &AppCoordinator) -> String {
        let ver = self.version_override();
        serialize_ui_snapshot(&coord.build_ui_snapshot(), &ver)
    }
}

fn serialize_ui_snapshot(snapshot: &UiAppStateSnapshot, version_override: &str) -> String {
    let mut val = serde_json::to_value(snapshot).expect("UiAppStateSnapshot serialization");
    if val.get("mirrorAspectMode").and_then(|v| v.as_str()) == Some("fit16x9") {
        val["mirrorAspectMode"] = serde_json::Value::String("fit_16x9".to_string());
    }
    if !version_override.trim().is_empty() {
        val["appVersion"] = serde_json::Value::String(version_override.trim().to_string());
    }
    serde_json::to_string(&val).expect("UiAppStateSnapshot json string")
}

fn parse_cast_mode(raw: &str) -> Result<CastMode, Error> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "mirror" => Ok(CastMode::Mirror),
        "extend" => Ok(CastMode::Extend),
        "app_window" | "appwindow" => Ok(CastMode::AppWindow),
        other => Err(Error::other(format!("unknown cast mode: {other}"))),
    }
}

fn parse_extend_preset(raw: &str) -> Result<VirtualDisplayPreset, Error> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "1080p60" => Ok(VirtualDisplayPreset::Hd1080p60),
        "4k_hidpi" => Ok(VirtualDisplayPreset::Uhd4kHidpi),
        "4k_2k_hidpi" => Ok(VirtualDisplayPreset::Uhd4k2kHidpi),
        "4k60" => Ok(VirtualDisplayPreset::Uhd4k60),
        other => Err(Error::other(format!(
            "unknown virtual display preset: {other}"
        ))),
    }
}

fn parse_mirror_aspect(raw: &str) -> Result<MirrorAspectMode, Error> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "keep_native" | "keepnative" => Ok(MirrorAspectMode::KeepNative),
        "fit_16x9" | "fit16x9" => Ok(MirrorAspectMode::Fit16x9),
        other => Err(Error::other(format!("unknown mirror aspect mode: {other}"))),
    }
}

fn parse_resolution_preset(raw: &str) -> Result<MirrorResolutionPreset, Error> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "native" => Ok(MirrorResolutionPreset::Native),
        "1080p" => Ok(MirrorResolutionPreset::Hd1080p),
        "4k" => Ok(MirrorResolutionPreset::Uhd4k),
        other => Err(Error::other(format!("unknown resolution preset: {other}"))),
    }
}

fn parse_quality_tier(raw: &str) -> Result<StreamQualityTier, Error> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "smooth" => Ok(StreamQualityTier::Smooth),
        "high" => Ok(StreamQualityTier::High),
        "ultra" => Ok(StreamQualityTier::Ultra),
        other => Err(Error::other(format!("unknown quality tier: {other}"))),
    }
}

fn build_demo_coordinator() -> Arc<AppCoordinator> {
    let demo_dir = std::env::temp_dir().join(format!("quickscreen-demo-{}", std::process::id()));
    let _ = std::fs::create_dir_all(&demo_dir);

    let clock = SessionMediaClock::new();
    let backends = PlatformSystemBackends::mock_preview(clock.clone());
    let favorites = Arc::new(FavoritesStore::with_path(demo_dir.join("favorites.json")));
    let cert_store = Arc::new(TrustedDeviceCertStore::with_path(
        demo_dir.join("trusted_certs.json"),
    ));
    let discovery = Arc::new(DeviceDiscoveryRegistry::new(Arc::clone(&favorites)));
    let transport = Arc::new(CoreSenderTransport::new(Arc::clone(&cert_store)));

    let controller = CastController::new(
        backends.virtual_display,
        backends.screen_capture,
        backends.audio_capture,
        transport,
        Some(Arc::clone(&cert_store)),
        backends.display_enumerator,
        backends.window_enumerator,
        clock,
        CastControllerConfig::default(),
    );

    let coordinator = AppCoordinator::new(
        favorites,
        cert_store,
        discovery,
        controller,
        Some(backends.power_monitor),
    );

    // Seed realistic demo devices (1 online 4K TV starred, 1 online 1080p TV, 1 offline favorite)
    let mut tv_4k = DiscoveredDevice::new("demo-tv-4k", "QuickScreen TV", "192.168.8.56");
    tv_4k.max_resolution = "3840x2160@60".to_string();
    tv_4k.organization_name = "大会议室 A".to_string();
    coordinator.discovery.upsert(tv_4k.clone());
    coordinator.toggle_favorite(&tv_4k.id);

    let mut tv_1080 = DiscoveredDevice::new("demo-tv-1080", "小会议室投影", "192.168.8.88");
    tv_1080.max_resolution = "1920x1080@60".to_string();
    tv_1080.organization_name = "3F 讨论间".to_string();
    coordinator.discovery.upsert(tv_1080);

    let mut offline_tv = DiscoveredDevice::new("demo-tv-offline", "127.0.0.1", "127.0.0.1");
    offline_tv.max_resolution = "1920x1080@60".to_string();
    coordinator.discovery.upsert(offline_tv.clone());
    coordinator.toggle_favorite(&offline_tv.id);
    coordinator.discovery.remove(&offline_tv.id);

    coordinator.select_device(Some(tv_4k.id));
    coordinator
}

fn build_production_coordinator() -> Arc<AppCoordinator> {
    let clock = SessionMediaClock::new();
    let backends = PlatformSystemBackends::native_default(clock.clone());
    let favorites = Arc::new(FavoritesStore::new());
    let cert_store = Arc::new(TrustedDeviceCertStore::new());
    let discovery = Arc::new(DeviceDiscoveryRegistry::new(Arc::clone(&favorites)));
    let transport = Arc::new(CoreSenderTransport::new(Arc::clone(&cert_store)));

    let controller = CastController::new(
        backends.virtual_display,
        backends.screen_capture,
        backends.audio_capture,
        transport,
        Some(Arc::clone(&cert_store)),
        backends.display_enumerator,
        backends.window_enumerator,
        clock,
        CastControllerConfig::default(),
    );

    let coordinator = AppCoordinator::new(
        favorites,
        cert_store,
        discovery,
        controller,
        Some(backends.power_monitor),
    );

    if let Err(err) = coordinator.discovery.start_mdns_scan() {
        eprintln!("[QuickScreen] mDNS discovery startup warning: {err}");
    }

    let controller_for_probe = Arc::clone(&coordinator.controller);
    coordinator.discovery.start_offline_favorites_probe_loop(
        OFFLINE_FAVORITE_PROBE_INTERVAL,
        QuickScreenDefaults::BOOTSTRAP_HTTP_PORT,
        move || controller_for_probe.active_target_device().map(|d| d.id),
    );

    coordinator
}

struct StateStream {
    rx: Receiver<String>,
    stop: Arc<AtomicBool>,
    engine_stopped: Arc<AtomicBool>,
}

impl Iterator for StateStream {
    type Item = Result<String, Error>;

    fn next(&mut self) -> Option<Self::Item> {
        loop {
            if self.stop.load(Ordering::Relaxed) || self.engine_stopped.load(Ordering::Relaxed) {
                return None;
            }
            match self.rx.recv_timeout(Duration::from_millis(150)) {
                Ok(mut latest) => {
                    while let Ok(newer) = self.rx.try_recv() {
                        latest = newer;
                    }
                    return Some(Ok(latest));
                }
                Err(RecvTimeoutError::Timeout) => continue,
                Err(RecvTimeoutError::Disconnected) => return None,
            }
        }
    }
}

impl Drop for StateStream {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
    }
}

impl Engine for NativeEngine {
    fn run_mute_watchdog(&self, parent_pid: u32) {
        sys_run_mute_watchdog(parent_pid);
    }

    fn recover_stale_mute(&self) -> String {
        match recover_stale_mute_on_startup() {
            Ok(outcome) => format!("{outcome:?}"),
            Err(err) => format!("error: {err}"),
        }
    }

    fn start(&self, app_version: String, demo: bool) -> Result<String, Error> {
        *self.app_version.lock().unwrap() = app_version;
        self.stopped.store(false, Ordering::SeqCst);

        let coord = self.rt.block_on(async move {
            if demo {
                build_demo_coordinator()
            } else {
                build_production_coordinator()
            }
        });

        let _ = coord.suspend_callback.set(|| {
            std::thread::spawn(|| { quality::run(r#"{"action":"stop"}"#); });
        });
        let initial = self.snapshot_json(&coord);
        *self.coordinator.lock().unwrap() = Some(coord);
        Ok(initial)
    }

    fn shutdown(&self, _ctx: &Context) -> Result<(), Error> {
        self.stopped.store(true, Ordering::SeqCst);
        quality::run(r#"{"action":"stop"}"#);
        let coord = self.coordinator.lock().unwrap().take();
        if let Some(coord) = coord {
            self.rt.block_on(async move {
                coord.discovery.stop_offline_favorites_probe_loop();
                coord.discovery.stop_mdns_scan();
                coord.disconnect().await;
            });
        }
        Ok(())
    }

    fn get_state(&self) -> Result<String, Error> {
        let coord = self.coord()?;
        Ok(self.snapshot_json(&coord))
    }

    fn watch_state(&self, _ctx: &Context) -> Stream<Result<String, Error>> {
        let Ok(coord) = self.coord() else {
            return Box::new(std::iter::empty());
        };
        let (tx, rx) = mpsc::sync_channel::<String>(32);
        let stream_stop = Arc::new(AtomicBool::new(false));
        let engine_stopped = Arc::clone(&self.stopped);
        let version_override = self.version_override();

        let mut updates = coord.subscribe_state_updates();
        let stop_for_task = Arc::clone(&stream_stop);
        let engine_stop_for_task = Arc::clone(&engine_stopped);
        let coord_for_task = Arc::clone(&coord);

        self.rt.spawn(async move {
            loop {
                if stop_for_task.load(Ordering::Relaxed)
                    || engine_stop_for_task.load(Ordering::Relaxed)
                {
                    break;
                }
                match tokio::time::timeout(Duration::from_millis(250), updates.recv()).await {
                    Ok(Ok(())) | Ok(Err(RecvError::Lagged(_))) => {
                        let json = serialize_ui_snapshot(
                            &coord_for_task.build_ui_snapshot(),
                            &version_override,
                        );
                        if tx.try_send(json).is_err() && stop_for_task.load(Ordering::Relaxed) {
                            break;
                        }
                    }
                    Ok(Err(RecvError::Closed)) => break,
                    Err(_) => continue,
                }
            }
        });

        Box::new(StateStream {
            rx,
            stop: stream_stop,
            engine_stopped,
        })
    }

    fn quality(&self, request: String) -> Result<String, Error> {
        let mut input: serde_json::Value = serde_json::from_str(&request)
            .map_err(|_| Error::other("无效的检测请求"))?;
        let coord = self.coord()?;
        let target = if matches!(input["action"].as_str(), Some("quick" | "full")) {
            let id = input["device_id"].as_str().ok_or_else(|| Error::other("未选目标"))?;
            let device = coord.quality_target(id)
                .filter(|d| Some(d.host.as_str()) == input["host"].as_str()
                    && Some(d.port as u64) == input["port"].as_u64()
                    && coord.selected_device_id().as_deref() == Some(id)
                    && coord.controller.active_target_device().is_none())
                .ok_or_else(|| Error::other("目标已切换、离线或正在投屏"))?;
            // Never depend on a UI snapshot for security decisions.
            if let Some(expected) = coord.cert_store.expected_fingerprint_for_device(&device) {
                input["fingerprint"] = expected.into();
            }
            Some(device)
        } else { None };
        let output = quality::run(&input.to_string());
        if let Some(device) = target {
            let result = serde_json::from_str::<serde_json::Value>(&output).unwrap_or_default();
            coord.record_probe_identity(
                &device, result["verified_fingerprint"].as_str(),
                result["identity_mismatch"] == true,
            );
        }
        Ok(output)
    }

    fn device_profile(&self, device_id: String, action: String, height: u32, fps: u32) -> Result<String, Error> {
        let coord = self.coord()?;
        coord.device_profile(&device_id, &action, height, fps).map_err(Error::other)?;
        Ok(self.snapshot_json(&coord))
    }

    fn resolve_target(&self, _ctx: &Context, input: String) -> Result<String, Error> {
        let coord = self.coord()?;
        self.rt.block_on(coord.resolve_target(&input)).map_err(|e| Error::other(e.to_string()))?;
        Ok(self.snapshot_json(&coord))
    }

    fn select_device(&self, device_id: String) -> Result<String, Error> {
        let coord = self.coord()?;
        let opt = if device_id.trim().is_empty() {
            None
        } else {
            Some(device_id)
        };
        coord.select_device(opt);
        Ok(self.snapshot_json(&coord))
    }

    fn toggle_favorite(&self, device_id: String) -> Result<String, Error> {
        let coord = self.coord()?;
        coord.toggle_favorite(&device_id);
        Ok(self.snapshot_json(&coord))
    }

    fn connect_device(&self, _ctx: &Context, device_id: String) -> Result<String, Error> {
        let coord = self.coord()?;
        self.rt.block_on(async {
            coord.connect_device_by_id(&device_id).await;
        });
        Ok(self.snapshot_json(&coord))
    }

    fn connect_quick_code(
        &self,
        _ctx: &Context,
        input: String,
    ) -> Result<QuickConnectOutcome, Error> {
        let coord = self.coord()?;
        let outcome = self.rt.block_on(async {
            match coord.connect_using_quick_code_or_address(&input).await {
                Ok(QuickConnectResult::Diagnostic { device }) => QuickConnectOutcome {
                    status: "diagnostic".to_string(),
                    device_id: device.id,
                    device_name: device.room_name,
                    error: String::new(),
                    state_json: self.snapshot_json(&coord),
                },
                Ok(QuickConnectResult::Connected { device }) => QuickConnectOutcome {
                    status: "connected".to_string(),
                    device_id: device.id,
                    device_name: device.room_name,
                    error: String::new(),
                    state_json: self.snapshot_json(&coord),
                },
                Ok(QuickConnectResult::NeedsWindowPicker { device }) => QuickConnectOutcome {
                    status: "needs_window_picker".to_string(),
                    device_id: device.id,
                    device_name: device.room_name,
                    error: String::new(),
                    state_json: self.snapshot_json(&coord),
                },
                Ok(QuickConnectResult::Cancelled) => QuickConnectOutcome {
                    status: "cancelled".to_string(),
                    device_id: String::new(),
                    device_name: String::new(),
                    error: String::new(),
                    state_json: self.snapshot_json(&coord),
                },
                Err(err) => QuickConnectOutcome {
                    status: "invalid".to_string(),
                    device_id: String::new(),
                    device_name: String::new(),
                    error: err.to_string(),
                    state_json: self.snapshot_json(&coord),
                },
            }
        });
        Ok(outcome)
    }

    fn disconnect(&self, _ctx: &Context) -> Result<String, Error> {
        let coord = self.coord()?;
        self.rt.block_on(async {
            coord.disconnect().await;
        });
        Ok(self.snapshot_json(&coord))
    }

    fn submit_pin(&self, _ctx: &Context, pin: String) -> Result<String, Error> {
        let coord = self.coord()?;
        self.rt.block_on(async {
            coord.controller.submit_pin(&pin).await;
        });
        Ok(self.snapshot_json(&coord))
    }

    fn cancel_pin(&self, _ctx: &Context) -> Result<String, Error> {
        let coord = self.coord()?;
        self.rt.block_on(async {
            coord.controller.cancel_pin_entry().await;
        });
        Ok(self.snapshot_json(&coord))
    }

    fn confirm_retrust_cert(&self, _ctx: &Context) -> Result<String, Error> {
        let coord = self.coord()?;
        self.rt.block_on(async {
            coord.confirm_target_certificate().await;
        });
        Ok(self.snapshot_json(&coord))
    }

    fn dismiss_cert_verification(&self) -> Result<String, Error> {
        let coord = self.coord()?;
        coord.controller.dismiss_cert_verification();
        Ok(self.snapshot_json(&coord))
    }

    fn clear_preempted_notice(&self) -> Result<String, Error> {
        let coord = self.coord()?;
        coord.controller.clear_preempted_notice();
        Ok(self.snapshot_json(&coord))
    }

    fn switch_mode(&self, _ctx: &Context, mode: String) -> Result<String, Error> {
        let parsed = parse_cast_mode(&mode)?;
        let coord = self.coord()?;
        self.rt.block_on(async {
            coord.controller.switch_mode(parsed).await;
        });
        Ok(self.snapshot_json(&coord))
    }

    fn update_extend_preset(&self, _ctx: &Context, preset: String) -> Result<String, Error> {
        let coord = self.coord()?;
        if let Some(id) = preset.strip_prefix("receiver:") {
            self.rt
                .block_on(coord.request_display(id))
                .map_err(Error::other)?;
        } else if let Some(options) = preset.strip_prefix("display:") {
            let (tier, scale) = options
                .split_once(':')
                .and_then(|(t, s)| Some((t.parse().ok()?, s.parse().ok()?)))
                .ok_or_else(|| Error::other("invalid display options"))?;
            self.rt
                .block_on(coord.set_display_options(tier, scale))
                .map_err(Error::other)?;
        } else {
            let parsed = parse_extend_preset(&preset)?;
            self.rt
                .block_on(coord.controller.update_extend_preset(parsed));
        }
        Ok(self.snapshot_json(&coord))
    }

    fn select_mirror_display(&self, _ctx: &Context, display_id: u32) -> Result<String, Error> {
        let coord = self.coord()?;
        self.rt.block_on(async {
            coord.controller.select_mirror_display(display_id).await;
        });
        Ok(self.snapshot_json(&coord))
    }

    fn update_mirror_aspect_mode(
        &self,
        _ctx: &Context,
        aspect_mode: String,
    ) -> Result<String, Error> {
        let parsed = parse_mirror_aspect(&aspect_mode)?;
        let coord = self.coord()?;
        self.rt.block_on(async {
            coord.controller.update_mirror_aspect_mode(parsed).await;
        });
        Ok(self.snapshot_json(&coord))
    }

    fn update_mirror_resolution_preset(
        &self,
        _ctx: &Context,
        preset: String,
    ) -> Result<String, Error> {
        let parsed = parse_resolution_preset(&preset)?;
        let coord = self.coord()?;
        self.rt.block_on(async {
            coord
                .controller
                .update_mirror_resolution_preset(parsed)
                .await;
        });
        Ok(self.snapshot_json(&coord))
    }

    fn update_window_resolution_preset(
        &self,
        _ctx: &Context,
        preset: String,
    ) -> Result<String, Error> {
        let parsed = parse_resolution_preset(&preset)?;
        let coord = self.coord()?;
        self.rt.block_on(async {
            coord
                .controller
                .update_window_resolution_preset(parsed)
                .await;
        });
        Ok(self.snapshot_json(&coord))
    }

    fn update_quality_tier(&self, tier: String) -> Result<String, Error> {
        let parsed = parse_quality_tier(&tier)?;
        let coord = self.coord()?;
        coord.controller.update_quality_tier(parsed);
        Ok(self.snapshot_json(&coord))
    }

    fn set_audio_to_tv(&self, _ctx: &Context, enabled: bool) -> Result<String, Error> {
        let coord = self.coord()?;
        self.rt.block_on(async {
            coord.controller.set_audio_to_tv(enabled).await;
        });
        Ok(self.snapshot_json(&coord))
    }

    fn set_audio_quality(&self, _ctx: &Context, hz: u32) -> Result<String, Error> {
        let coord = self.coord()?;
        self.rt.block_on(coord.controller.set_audio_quality(hz));
        Ok(self.snapshot_json(&coord))
    }

    fn set_dual_audio(&self, enabled: bool) -> Result<String, Error> {
        let coord = self.coord()?;
        coord.controller.set_dual_audio(enabled);
        Ok(self.snapshot_json(&coord))
    }

    fn refresh_displays(&self) -> Result<String, Error> {
        let coord = self.coord()?;
        coord.controller.refresh_physical_displays();
        Ok(self.snapshot_json(&coord))
    }

    fn refresh_shareable_windows(&self, _ctx: &Context) -> Result<String, Error> {
        let coord = self.coord()?;
        self.rt.block_on(async {
            let _ = coord.controller.refresh_shareable_windows().await;
        });
        Ok(self.snapshot_json(&coord))
    }

    fn select_shareable_window(&self, _ctx: &Context, window_id: u64) -> Result<String, Error> {
        let coord = self.coord()?;
        self.rt.block_on(async {
            coord
                .controller
                .select_shareable_window_by_id(window_id)
                .await;
        });
        Ok(self.snapshot_json(&coord))
    }

    fn set_tray_only_mode(&self, enabled: bool) -> Result<String, Error> {
        let coord = self.coord()?;
        coord.set_tray_only_mode(enabled);
        Ok(self.snapshot_json(&coord))
    }

    fn set_fixed_fps(&self, fps: u32) -> Result<String, Error> {
        let coord = self.coord()?;
        coord.set_fixed_fps(fps);
        Ok(self.snapshot_json(&coord))
    }

    fn set_auto_reduce_resolution(&self, enabled: bool) -> Result<String, Error> {
        let coord = self.coord()?;
        coord.set_auto_reduce_resolution(enabled);
        Ok(self.snapshot_json(&coord))
    }

    fn install_vdd_driver(&self, _ctx: &Context) -> Result<String, Error> {
        let coord = self.coord()?;
        let _ = coord.controller.install_vdd_driver();
        coord.controller.refresh_physical_displays();
        Ok(self.snapshot_json(&coord))
    }

    fn refresh_vdd_status(&self) -> Result<String, Error> {
        let coord = self.coord()?;
        let _ = coord.controller.refresh_vdd_status();
        Ok(self.snapshot_json(&coord))
    }
}
