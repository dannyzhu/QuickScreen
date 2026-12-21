//! User-approved preferences only. Capture targets, negotiated stream values,
//! session tokens, addresses and credentials must never enter this store.
use super::*;
use serde::{Deserialize, Serialize};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    io::Write,
    path::{Path, PathBuf},
};

#[derive(Clone, Default, Deserialize, Serialize)]
#[serde(default, deny_unknown_fields)]
struct Options {
    mode: Option<CastMode>,
    extend: Option<VirtualDisplayPreset>,
    mirror: Option<MirrorResolutionPreset>,
    window: Option<MirrorResolutionPreset>,
    aspect: Option<MirrorAspectMode>,
    tier: Option<StreamQualityTier>,
    audio: Option<bool>,
    audio_quality_hz: Option<u32>,
    dual: Option<bool>,
    fps: Option<u32>,
    adaptive: Option<bool>,
}

impl Options {
    fn capture(g: &ControllerState, fps: u32, adaptive: bool) -> Self {
        Self {
            mode: Some(g.selected_mode),
            extend: Some(g.selected_preset),
            mirror: Some(g.mirror_resolution_preset),
            window: Some(g.window_resolution_preset),
            aspect: Some(g.mirror_aspect_mode),
            tier: Some(g.quality_tier),
            audio: Some(g.audio_to_tv_enabled),
            audio_quality_hz: Some(g.audio_quality_hz),
            dual: Some(g.dual_audio_enabled),
            fps: Some(fps),
            adaptive: Some(adaptive),
        }
    }

    fn apply(&self, g: &mut ControllerState, fps: &mut u32, adaptive: &mut bool) {
        g.selected_mode = self.mode.unwrap_or(g.selected_mode);
        g.selected_preset = self.extend.unwrap_or(g.selected_preset);
        g.mirror_resolution_preset = self.mirror.unwrap_or(g.mirror_resolution_preset);
        g.window_resolution_preset = self.window.unwrap_or(g.window_resolution_preset);
        g.mirror_aspect_mode = self.aspect.unwrap_or(g.mirror_aspect_mode);
        g.quality_tier = self.tier.unwrap_or(g.quality_tier);
        g.audio_to_tv_enabled = self.audio.unwrap_or(g.audio_to_tv_enabled);
        if let Some(hz @ (16_000 | 24_000 | 32_000 | 48_000)) = self.audio_quality_hz {
            g.audio_quality_hz = hz;
        }
        g.dual_audio_enabled = self.dual.unwrap_or(g.dual_audio_enabled);
        *fps = self.fps.unwrap_or(*fps);
        *adaptive = self.adaptive.unwrap_or(*adaptive);
    }

    fn recommend(&mut self, mode: CastMode, height: u32, fps: u32) -> Result<(), String> {
        if !matches!(height, 0 | 1080 | 2160)
            || !matches!(fps, 0 | 15 | 20 | 24 | 30 | 60)
            || (height == 0 && fps == 0)
        {
            return Err("当前设备不支持该建议档位".into());
        }
        if fps > 0 {
            self.fps = Some(if fps == 60 { 0 } else { fps });
        }
        if height > 0 {
            let res = if height == 2160 {
                MirrorResolutionPreset::Uhd4k
            } else {
                MirrorResolutionPreset::Hd1080p
            };
            match mode {
                CastMode::Mirror => self.mirror = Some(res),
                CastMode::AppWindow => self.window = Some(res),
                CastMode::Extend => {
                    self.extend = Some(if height == 2160 {
                        VirtualDisplayPreset::Uhd4k60
                    } else {
                        VirtualDisplayPreset::Hd1080p60
                    })
                }
            }
        }
        Ok(())
    }
}

#[derive(Clone, Deserialize, Serialize)]
struct Entry {
    enabled: bool,
    fingerprint: String,
    options: Options,
}

type Entries = BTreeMap<String, Entry>;

pub(super) struct Profiles {
    path: PathBuf,
    entries: Entries,
    blocked: BTreeSet<String>,
    global: Option<Options>,
    current: Option<String>,
    pub(super) fps: u32,
    pub(super) adaptive: bool,
    corrupt: bool,

    pub(super) notice: String,
}

impl Profiles {
    pub(super) fn new(favorites: &FavoritesStore) -> Self {
        let path = favorites.storage_path().with_extension("profiles.json");
        let stored = match fs::read(&path) {
            Ok(bytes) => serde_json::from_slice::<Entries>(&bytes)
                .ok()
                .filter(|entries| {
                    entries.values().all(|entry| {
                        matches!(entry.options.fps, None | Some(0 | 15 | 20 | 24 | 30))
                    })
                }),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Some(Entries::new()),
            _ => None,
        };
        let corrupt = stored.is_none();
        Self {
            path,
            entries: stored.unwrap_or_default(),
            blocked: BTreeSet::new(),
            global: None,
            current: None,
            fps: favorites.fixed_fps(),
            adaptive: favorites.auto_reduce_resolution(),
            corrupt,
            notice: if corrupt {
                "设备配置无法读取，已使用默认值。请检查配置文件。".into()
            } else {
                String::new()
            },
        }
    }

    fn commit(&mut self, entries: Entries) -> Result<(), String> {
        if self.corrupt {
            return Err(self.notice.clone());
        }
        write_atomic(&self.path, &entries)
            .map_err(|_| "无法写入设备配置，保留原有设置。请检查磁盘和权限。".to_owned())?;
        self.entries = entries;
        Ok(())
    }

    pub(super) fn status(&self, id: &str, fp: &str) -> &'static str {
        if self.blocked.contains(id) {
            return "blocked";
        }
        if self.corrupt
            || id.is_empty()
            || id.starts_with("manual-")
            || id.starts_with("bonjour-")
            || id.parse::<std::net::IpAddr>().is_ok()
            || fp.is_empty()
        {
            return "unverified";
        }
        match self.entries.get(id) {
            Some(e) if e.fingerprint != fp => "changed",
            Some(e) if e.enabled => "enabled",
            Some(_) => "disabled",
            None => "none",
        }
    }

    fn restore(&mut self, g: &mut ControllerState, id: Option<&str>, fp: &str, force: bool) {
        if !force
            && self.current.as_deref() == id
            && !id.is_some_and(|i| self.status(i, fp) == "changed")
        {
            return;
        }
        if !self.corrupt {
            self.notice.clear();
        }
        if self.current.is_none() {
            self.global = Some(Options::capture(g, self.fps, self.adaptive));
        } else {
            g.selected_window_id = None;
            g.pending_connect_device_awaiting_window = None;
        }

        self.current = id.map(str::to_owned);
        if let Some(global) = &self.global {
            global.apply(g, &mut self.fps, &mut self.adaptive);
        }
        if let Some(id) = id {
            if self.status(id, fp) == "enabled" {
                g.selected_window_id = None;
                self.entries[id]
                    .options
                    .apply(g, &mut self.fps, &mut self.adaptive);
            }
        }
    }

    pub(super) fn target_selected(&self) -> bool {
        self.current.is_some()
    }
}

pub(super) fn write_atomic(path: &Path, entries: &impl Serialize) -> std::io::Result<()> {
    if let Some(dir) = path.parent() {
        fs::create_dir_all(dir)?;
    }
    let tmp = path.with_extension(format!("{}.tmp", rand::random::<u64>()));
    let mut file = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&tmp)?;
    let result = (|| {
        file.write_all(&serde_json::to_vec(entries)?)?;
        file.sync_all()?;
        drop(file);
        fs::rename(&tmp, path)
    })();
    if result.is_err() {
        let _ = fs::remove_file(tmp);
    }
    result
}

impl AppCoordinator {
    /// Bind only the verified peer of the still-selected endpoint. A preflight
    /// may suspend preferences but can never replace an existing trust pin.
    pub fn record_probe_identity(
        &self,
        device: &DiscoveredDevice,
        fingerprint: Option<&str>,
        mismatch: bool,
    ) {
        use crate::cert_store::CertTrustVerificationResult;
        let mut profiles = self.profiles.lock().unwrap();
        if profiles.current.as_ref() != Some(&device.id)
            || self.controller.active_target_device().is_some()
            || !self
                .discovery
                .resolve_locked_device(Some(&device.id))
                .is_some_and(|d| d.host == device.host && d.port == device.port)
        {
            return;
        }
        let id = &device.id;
        let blocked = if mismatch {
            true
        } else if let Some(fp) = fingerprint {
            let fp = TrustedDeviceCertStore::normalize(fp);
            if fp.len() != 64 || !fp.bytes().all(|b| b.is_ascii_hexdigit()) {
                return;
            }
            matches!(
                self.cert_store.verify_or_trust_device(device, &fp),
                CertTrustVerificationResult::Mismatch { .. }
            )
        } else {
            return;
        };
        let changed = if blocked {
            profiles.blocked.insert(id.clone())
        } else {
            profiles.blocked.remove(id)
        };
        if changed {
            let fp = self
                .cert_store
                .expected_fingerprint(id, None)
                .unwrap_or_default();
            profiles.restore(
                &mut self.controller.inner.lock().unwrap(),
                Some(id),
                &fp,
                true,
            );
            self.controller.clamp_presets(Some(device));
            self.sync_capture_policy(&profiles);
        }
        self.notify_change();
    }

    pub async fn confirm_target_certificate(&self) {
        let Some(pending) = self.controller.pending_cert_verification() else {
            return;
        };
        self.cert_store
            .trust_device(&pending.actual_fingerprint, &pending.device);
        self.profiles
            .lock()
            .unwrap()
            .blocked
            .remove(&pending.device.id);
        self.controller.dismiss_cert_verification();
        self.apply_target(Some(pending.device.id.clone()), Some(&pending.device), true);
        self.controller.connect(pending.device).await;
    }

    fn sync_capture_policy(&self, profiles: &Profiles) {
        self.controller.screen_capturer.set_fixed_fps(profiles.fps);
        self.controller
            .screen_capturer
            .set_auto_reduce_resolution(profiles.adaptive);
    }

    pub(super) fn apply_target(
        &self,
        id: Option<String>,
        target: Option<&DiscoveredDevice>,
        force: bool,
    ) {
        let mut profiles = self.profiles.lock().unwrap();
        let fp = id
            .as_deref()
            .and_then(|i| self.cert_store.expected_fingerprint(i, None))
            .unwrap_or_default();
        {
            let mut g = self.controller.inner.lock().unwrap();
            profiles.restore(&mut g, id.as_deref(), &fp, force);
            if target.is_some()
                && (g.selected_preset.clamped(target) != g.selected_preset
                    || g.mirror_resolution_preset.clamped(target) != g.mirror_resolution_preset
                    || g.window_resolution_preset.clamped(target) != g.window_resolution_preset)
            {
                profiles.notice =
                    "当前目标不支持已选清晰度，界面已匹配可用档位，保存的偏好未变。".into();
            }
        }
        *self.diagnostic_target.lock().unwrap() = None;
        *self.selected_device_id.lock().unwrap() = id;
        self.sync_capture_policy(&profiles);
        self.controller.clamp_presets(target);
        self.notify_change();
    }

    pub(super) fn restore_after_cast(&self) {
        let id = self.selected_device_id();
        let target = self.discovery.resolve_locked_device(id.as_deref());
        if id.is_some() {
            self.apply_target(id, target.as_ref(), true);
        }
    }

    pub fn device_profile(
        &self,
        id: &str,
        action: &str,
        height: u32,
        fps: u32,
    ) -> Result<(), String> {
        let Some(target) = self.discovery.resolve_locked_device(Some(id)) else {
            return Err("设备已离线".into());
        };
        let mut profiles = self.profiles.lock().unwrap();
        if profiles.current.as_deref() != Some(id) {
            return Err("目标已切换，请重新选择".into());
        }
        let fp = self
            .cert_store
            .expected_fingerprint(id, None)
            .unwrap_or_default();
        let status = profiles.status(id, &fp);
        let mut g = self.controller.inner.lock().unwrap();
        if !matches!(g.state, CastSessionState::Idle) || g.pending_cert_verification.is_some() {
            return Err("请在未连接时设置设备偏好".into());
        }
        if action != "once"
            && (matches!(status, "unverified" | "blocked")
                || (status == "changed" && action != "reset"))
        {
            return Err("请先通过普通投屏确认设备身份，身份变更后请先清除旧配置".into());
        }
        if height == 2160 && !target.resolution_spec().supports_4k() {
            return Err("目标不支持 4K".into());
        }
        let mut entries = profiles.entries.clone();
        let mut current = Options::capture(&g, profiles.fps, profiles.adaptive);
        match action {
            "disable" | "enable" => {
                entries.get_mut(id).ok_or("尚未保存配置")?.enabled = action == "enable";
            }
            "reset" => {
                entries.remove(id);
            }
            "once" | "recommend" | "save" => {
                if action != "save" {
                    current.recommend(g.selected_mode, height, fps)?;
                }
                if action == "once" {
                    let Profiles { fps, adaptive, .. } = &mut *profiles;
                    current.apply(&mut g, fps, adaptive);

                    profiles.notice = "建议仅用于本次投屏，未写入设备配置。".into();
                    drop(g);
                    self.sync_capture_policy(&profiles);
                    self.notify_change();
                    return Ok(());
                }
                let mut options = current;
                if action == "recommend" {
                    options = entries
                        .get(id)
                        .map(|e| e.options.clone())
                        .unwrap_or_default();
                    options.mode = Some(g.selected_mode);
                    options.recommend(g.selected_mode, height, fps)?;
                }
                entries.insert(
                    id.to_owned(),
                    Entry {
                        enabled: true,
                        fingerprint: fp.clone(),
                        options,
                    },
                );
            }
            _ => return Err("未知配置操作".into()),
        }
        profiles.commit(entries)?;
        if action == "save" {
            profiles.notice = "已保存投屏设置。".into();
        } else {
            profiles.restore(&mut g, Some(id), &fp, true);
        }
        drop(g);
        self.controller.clamp_presets(Some(&target));
        self.sync_capture_policy(&profiles);
        self.notify_change();
        Ok(())
    }
}
