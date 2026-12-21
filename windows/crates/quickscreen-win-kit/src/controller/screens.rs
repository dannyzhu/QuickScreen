use super::*;
use crate::{DisplayMatch, DisplayModePreview, DisplayOptions};
use std::collections::BTreeMap;
use std::path::PathBuf;

impl CastController {
    pub(super) fn watch_display(self: &Arc<Self>, owner: u64, session_id: String) {
        let weak = Arc::downgrade(self);
        self.spawn_on_runtime(async move {
            loop {
                tokio::time::sleep(Duration::from_millis(250)).await;
                let Some(ctrl) = weak.upgrade() else { return };
                if ctrl.current_connect_operation_id() != owner {
                    return;
                }
                let Some(remote) = ctrl.transport.display_state(&session_id).await else {
                    continue;
                };
                let (refresh, quality) = {
                    let mut g = ctrl.inner.lock().unwrap();
                    if g.connect_operation_id != owner {
                        return;
                    }
                    if g.remote.as_ref() == Some(&remote) || g.switching_generation.is_some() {
                        continue;
                    }
                    let CastSessionState::Streaming { session } = g.state.clone() else {
                        continue;
                    };
                    let old = g.matched(&session.device, Some(session.codec));
                    let changed = g
                        .remote
                        .as_ref()
                        .and_then(|s| s.current.as_ref())
                        .map(|t| &t.id)
                        != remote.current.as_ref().map(|t| &t.id);
                    g.remote = Some(remote);
                    let old_quality = g.quality_tier;
                    if changed && g.remote.as_ref().is_some_and(|r| r.current.is_some()) {
                        g.screen_options = ctrl.load_screen(&g, &session.device);
                        g.quality_tier = g.screen_options.quality.unwrap_or(g.base_quality);
                    }
                    let next = g.matched(&session.device, Some(session.codec));
                    if next.is_some()
                        && g.last_error.as_deref() == Some("接收端目标显示器已断开，等待恢复")
                    {
                        g.last_error = None;
                    }
                    let refresh = if next.is_none() {
                        g.last_error = Some("接收端目标显示器已断开，等待恢复".into());
                        false
                    } else {
                        session.mode == CastMode::Extend && old != next
                    };
                    let quality = (old_quality != g.quality_tier).then(|| {
                        (
                            StreamQualityTier::recommended_bitrate_kbps(
                                session.width,
                                session.height,
                                session.codec,
                                g.quality_tier,
                            ),
                            g.quality_tier.encoder_quality(),
                        )
                    });
                    (refresh, quality)
                };
                if let Some((rate, quality)) = quality {
                    ctrl.screen_capturer.update_encoding_quality(rate, quality);
                }
                ctrl.notify_change();
                if refresh {
                    ctrl.rematch(owner).await;
                }
            }
        });
    }
}

// This operation does not change the audio scope, generation or media clock.
impl CastController {
    async fn rematch(self: &Arc<Self>, owner: u64) {
        let (mut session, generation, driver, id) = {
            let mut g = self.inner.lock().unwrap();
            let CastSessionState::Streaming { session } = g.state.clone() else {
                return;
            };
            if session.mode != CastMode::Extend
                || g.connect_operation_id != owner
                || g.switching_generation.is_some()
            {
                return;
            }
            let Some(driver) = g.matched(&session.device, Some(session.codec)) else {
                return;
            };
            let Some(id) = session.display_id else { return };
            if !self.virtual_display.active_display().is_some_and(|h| {
                h.display_id == id && h.device_id == session.device.id && h.preset != driver
            }) {
                return;
            }
            g.switching_generation = Some(g.capture_generation);
            (session, g.capture_generation, driver, id)
        };
        let current = || {
            let g = self.inner.lock().unwrap();
            g.connect_operation_id == owner
                && g.capture_generation == generation
                && matches!(g.state, CastSessionState::Streaming { .. })
        };
        let result: Result<(), String> = async {
            self.screen_capturer.stop_capture().await;
            if !current() {
                return Ok(());
            }
            self.send_queue.clear_pending_video();
            let vdd = self.virtual_display.clone();
            let changed = tokio::task::spawn_blocking(move || {
                if !vdd.active_display().is_some_and(|h| h.display_id == id) {
                    return Err(VirtualDisplayError::DisplayNotFound(id));
                }
                vdd.update_preset(driver)
            })
            .await
            .map_err(|_| "无法更新副屏")?;
            if matches!(changed, Err(VirtualDisplayError::DisplayNotFound(_))) {
                return Err("虚拟副屏身份已变化，为保护隐私已停止投屏".into());
            }
            if !current() {
                return Ok(());
            }
            let actual = self
                .virtual_display
                .active_display()
                .filter(|h| h.display_id == id && h.device_id == session.device.id)
                .ok_or("目标虚拟显示器已断开")?
                .preset;
            let (w, h, fps) = (
                actual.pixel_width(),
                actual.pixel_height(),
                actual.refresh_rate_hz(),
            );
            self.transport
                .send_switch_mode(CastMode::Extend, w, h, fps)
                .await
                .map_err(|e| e.to_string())?;
            if !current() {
                return Ok(());
            }
            self.start_capture_for_target(
                CaptureTarget::Display {
                    id,
                    preserves_aspect_ratio: true,
                    require_secondary: true,
                },
                w,
                h,
                fps,
                session.codec,
                owner,
                generation,
            )
            .await?;
            if !current() {
                return Ok(());
            }
            session.width = w;
            session.height = h;
            session.fps = fps;
            let mut g = self.inner.lock().unwrap();
            if g.capture_generation == generation
                && g.connect_operation_id == owner
                && matches!(g.state, CastSessionState::Streaming { .. })
            {
                g.active_session = Some(session.clone());
                g.state = CastSessionState::Streaming { session };
                g.last_error = changed
                    .err()
                    .map(|_| "驱动无法切换，已保留原副屏尺寸".into());
            }
            Ok(())
        }
        .await;
        {
            let mut g = self.inner.lock().unwrap();
            if g.capture_generation != generation || g.connect_operation_id != owner {
                return;
            }
            g.switching_generation = None;
        }
        if let Err(error) = result {
            self.finish_host_session(owner, None).await;
            let mut g = self.inner.lock().unwrap();
            if g.connect_operation_id == owner.wrapping_add(1) {
                g.last_error = Some(error);
            }
        }
        self.notify_change();
    }
}

type SavedScreens = BTreeMap<String, DisplayOptions>;
impl CastController {
    // Bind local preferences to the authenticated receiver and opaque screen ID.
    // Do not record IP addresses, labels, display sizes or capture data.
    fn screen_key(&self, g: &ControllerState, d: &DiscoveredDevice) -> Option<(PathBuf, String)> {
        let fingerprint = self
            .cert_store
            .as_ref()?
            .expected_fingerprint_for_device(d)?;
        let id = match &g.remote {
            Some(remote) => remote.current.as_ref()?.id.as_str(),
            None if d.display_px.is_some() => "default",
            None => return None,
        };
        Some((
            self.connection_history
                .get()?
                .storage_path()
                .with_extension("screens.json"),
            format!("{fingerprint}/{id}"),
        ))
    }
    pub(super) fn load_screen(&self, g: &ControllerState, d: &DiscoveredDevice) -> DisplayOptions {
        self.screen_key(g, d)
            .and_then(|(file, key)| {
                let entries: SavedScreens =
                    serde_json::from_slice(&std::fs::read(file).ok()?).ok()?;
                entries.get(&key).copied()
            })
            .unwrap_or_default()
    }
    pub(super) fn save_screen(
        &self,
        g: &ControllerState,
        d: &DiscoveredDevice,
    ) -> Result<(), String> {
        let Some((file, key)) = self.screen_key(g, d) else {
            return Ok(());
        };
        let mut entries: SavedScreens = match std::fs::read(&file) {
            Ok(bytes) => serde_json::from_slice(&bytes).map_err(|_| "显示器偏好无法读取")?,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => SavedScreens::default(),
            _ => return Err("显示器偏好无法读取".into()),
        };
        entries.insert(key, g.screen_options);
        profile::write_atomic(&file, &entries).map_err(|_| "显示器偏好无法写入".into())
    }
    pub(super) fn display_match(&self, d: &DiscoveredDevice) -> Option<DisplayMatch> {
        let driver = self.virtual_display.active_display();
        let g = self.inner.lock().unwrap();
        let active = match &g.state {
            CastSessionState::Streaming { session } if d.id == session.device.id => Some(session),
            _ => None,
        };
        let codec = active.map(|s| s.codec);
        let remote = active.and(g.remote.as_ref());
        let target = remote.and_then(|s| s.current.as_ref());
        let options = if active.is_some() {
            g.screen_options
        } else {
            g.pending_screen
                .as_ref()
                .filter(|(id, _)| id == &d.id)
                .map(|(_, val)| *val)
                .unwrap_or_default()
        };
        let mut modes = vec![];
        let mut resolved_scale = 0;
        for tier in [0, 1440, 1080] {
            let choice = DisplayOptions { tier, ..options };
            let Some(VirtualDisplayPreset::Matched {
                width,
                height,
                scale,
                ..
            }) = (match target {
                Some(t) => {
                    d.resolve_pixels(t.width, t.height, t.hz, t.logical_width, choice, codec)
                }
                None if remote.is_some() => None,
                None => d.matched_display(choice, codec),
            })
            else {
                continue;
            };
            if tier == options.tier {
                resolved_scale = scale
            }
            if tier == options.tier
                || !modes
                    .iter()
                    .any(|m: &DisplayModePreview| m.width == width && m.height == height)
            {
                modes.push(DisplayModePreview {
                    tier,
                    width,
                    height,
                });
            }
        }
        if modes.is_empty() && remote.is_none() {
            return None;
        }
        let mut actual_scale = 0;
        let actual = active
            .filter(|s| s.mode == CastMode::Extend)
            .and(driver)
            .map(|v| {
                if let VirtualDisplayPreset::Matched { scale, .. } = v.preset {
                    actual_scale = scale;
                }
                DisplayModePreview {
                    tier: 0,
                    width: v.preset.pixel_width(),
                    height: v.preset.pixel_height(),
                }
            });
        Some(DisplayMatch {
            options,
            modes,
            resolved_scale,
            actual,
            actual_scale,
            current_id: target.map(|t| t.id.clone()).unwrap_or_default(),
            choices: remote.map(|r| r.choices.clone()).unwrap_or_default(),
        })
    }
}

impl AppCoordinator {
    pub async fn request_display(&self, id: &str) -> Result<(), String> {
        let session_id = {
            let g = self.controller.inner.lock().unwrap();
            let CastSessionState::Streaming { session } = &g.state else {
                return Err("请先连接接收端".into());
            };
            if !g
                .remote
                .as_ref()
                .is_some_and(|r| r.choices.iter().any(|t| t.id == id))
            {
                return Err("该显示器不可选".into());
            }
            session.session_id.clone()
        };
        self.controller
            .transport
            .select_display(&session_id, id)
            .await
            .map_err(|e| e.to_string())
    }

    pub async fn set_display_options(&self, tier: u32, scale: u32) -> Result<(), String> {
        if !matches!(tier, 0 | 1080 | 1440) || !matches!(scale, 0 | 100 | 150 | 200) {
            return Err("不支持的显示档位".into());
        }
        let options = DisplayOptions {
            tier,
            scale,
            quality: None,
        };
        let target = self
            .discovery
            .resolved_target_device(self.selected_device_id().as_deref());
        let owner = {
            let mut g = self.controller.inner.lock().unwrap();
            match g.state.clone() {
                CastSessionState::Idle => {
                    let d = target.ok_or("请先选择接收端")?;
                    if d.matched_display(options, None).is_none() {
                        return Err("接收端不支持自动匹配".into());
                    }
                    g.pending_screen = Some((d.id, options));
                    None
                }
                CastSessionState::Streaming { session }
                    if g.switching_generation.is_none()
                        && (g.vdd_status != VddDriverStatus::VmwareTools || scale == 0) =>
                {
                    if g.matched(&session.device, Some(session.codec)).is_none() {
                        return Err("未找到目标显示器".into());
                    }
                    let old = g.screen_options;
                    g.screen_options = DisplayOptions {
                        quality: old.quality,
                        ..options
                    };
                    if let Err(e) = self.controller.save_screen(&g, &session.device) {
                        g.screen_options = old;
                        return Err(e);
                    }
                    Some(g.connect_operation_id)
                }
                _ => return Err("请停止投屏后修改".into()),
            }
        };
        if let Some(owner) = owner {
            self.controller.rematch(owner).await
        }
        self.notify_change();
        Ok(())
    }
}
