use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};

use crate::models::{DiscoveredDevice, FavoriteDeviceRecord};

pub fn default_app_data_dir() -> PathBuf {
    if let Ok(appdata) = std::env::var("APPDATA") {
        if !appdata.trim().is_empty() {
            return PathBuf::from(appdata).join("QuickScreen");
        }
    }
    if let Ok(home) = std::env::var("HOME") {
        if !home.trim().is_empty() {
            return PathBuf::from(home).join(".config").join("QuickScreen");
        }
    }
    std::env::temp_dir().join("QuickScreen")
}

pub(crate) fn atomic_write_json(path: &Path, bytes: &[u8]) {
    if let Some(parent) = path.parent() {
        let _ = fs::create_dir_all(parent);
    }
    let tmp = path.with_extension("json.tmp");
    if fs::write(&tmp, bytes).is_ok() {
        if fs::rename(&tmp, path).is_ok() {
            return;
        }
        // Windows rename does not overwrite existing files on older semantics; remove & retry.
        let _ = fs::remove_file(path);
        if fs::rename(&tmp, path).is_ok() {
            return;
        }
        let _ = fs::remove_file(&tmp);
    }
    let _ = fs::write(path, bytes);
}

fn now_epoch_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as u64
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct PersistedFavoritesPayload {
    #[serde(default)]
    ids: Vec<String>,
    #[serde(default)]
    records: HashMap<String, FavoriteDeviceRecord>,
    #[serde(default)]
    recent: Vec<FavoriteDeviceRecord>,
    #[serde(default)]
    manual_ids: Vec<String>,
    #[serde(default)]
    tray_only_mode: bool,
    #[serde(default)]
    fixed_fps: u32,
    #[serde(default)]
    auto_reduce_resolution: bool,
}

#[derive(Debug, Default)]
struct InnerState {
    favorites: HashSet<String>,
    recent: Vec<FavoriteDeviceRecord>,
    manual_devices: HashSet<String>,
    records: HashMap<String, FavoriteDeviceRecord>,
    tray_only_mode: bool,
    fixed_fps: u32,
    auto_reduce_resolution: bool,
}

pub struct FavoritesStore {
    storage_path: PathBuf,
    state: Mutex<InnerState>,
}

impl FavoritesStore {
    pub fn new() -> Self {
        let path = default_app_data_dir().join("favorites.json");
        Self::with_path(path)
    }

    pub fn with_path(path: impl Into<PathBuf>) -> Self {
        let storage_path = path.into();
        let loaded = Self::load(&storage_path);
        Self {
            storage_path,
            state: Mutex::new(loaded),
        }
    }

    pub fn storage_path(&self) -> &Path {
        &self.storage_path
    }

    pub fn starred_device_ids(&self) -> HashSet<String> {
        self.state.lock().unwrap().favorites.clone()
    }

    pub fn favorite_records(&self) -> Vec<FavoriteDeviceRecord> {
        let guard = self.state.lock().unwrap();
        let mut list: Vec<FavoriteDeviceRecord> = guard
            .favorites
            .iter()
            .filter_map(|id| guard.records.get(id).cloned())
            .collect();
        list.sort_by(|a, b| {
            a.room_name
                .to_lowercase()
                .cmp(&b.room_name.to_lowercase())
                .then_with(|| a.room_name.cmp(&b.room_name))
                .then_with(|| a.id.cmp(&b.id))
        });
        list
    }

    pub fn manual_records(&self) -> Vec<FavoriteDeviceRecord> {
        let guard = self.state.lock().unwrap();
        let mut list: Vec<FavoriteDeviceRecord> = guard
            .manual_devices
            .iter()
            .filter_map(|id| guard.records.get(id).cloned())
            .collect();
        list.sort_by(|a, b| {
            a.room_name
                .to_lowercase()
                .cmp(&b.room_name.to_lowercase())
                .then_with(|| a.room_name.cmp(&b.room_name))
                .then_with(|| a.id.cmp(&b.id))
        });
        list
    }

    pub fn record(&self, device_id: &str) -> Option<FavoriteDeviceRecord> {
        self.state.lock().unwrap().records.get(device_id).cloned()
    }

    pub fn is_favorite(&self, device_id: &str) -> bool {
        self.state.lock().unwrap().favorites.contains(device_id)
    }

    pub fn is_manual_device(&self, device_id: &str) -> bool {
        self.state.lock().unwrap().manual_devices.contains(device_id)
    }

    // Only successful connections, never advertisements. No automatic stars.
    pub fn remember_connection(&self, device: &DiscoveredDevice) {
        if device.id.trim().is_empty() || device.host.trim().is_empty() { return; }
        let mut record = FavoriteDeviceRecord::from_device(device, now_epoch_ms());
        record.organization_name.clear();
        record.room_name.clear();
        let mut state = self.state.lock().unwrap();
        state.recent.retain(|r| r.id != device.id);
        state.recent.insert(0, record);
        state.recent.truncate(5);
        Self::save(&Self::make_payload(&state), &self.storage_path);
    }

    pub fn recent_connections(&self) -> Vec<FavoriteDeviceRecord> {
        let now = now_epoch_ms();
        self.state.lock().unwrap().recent.iter()
            .filter(|r| now.saturating_sub(r.last_seen_at_ms) < 7 * 86_400_000)
            .cloned().collect()
    }

    pub fn tray_only_mode(&self) -> bool {
        self.state.lock().unwrap().tray_only_mode
    }

    pub fn set_tray_only_mode(&self, enabled: bool) {
        let payload = {
            let mut guard = self.state.lock().unwrap();
            if guard.tray_only_mode == enabled {
                return;
            }
            guard.tray_only_mode = enabled;
            Self::make_payload(&guard)
        };
        Self::save(&payload, &self.storage_path);
    }

    fn valid_fps(value:u32) -> u32 {
        match value { 15 | 20 | 24 | 30 => value, _ => 0 }
    }

    pub fn fixed_fps(&self) -> u32 {
        self.state.lock().unwrap().fixed_fps
    }

    pub fn set_fixed_fps(&self, value:u32) {
        let mut guard = self.state.lock().unwrap();
        guard.fixed_fps = Self::valid_fps(value);
        Self::save(&Self::make_payload(&guard), &self.storage_path);
    }

    pub fn auto_reduce_resolution(&self) -> bool {
        self.state.lock().unwrap().auto_reduce_resolution
    }

    pub fn set_auto_reduce_resolution(&self, enabled: bool) {
        let payload = {
            let mut guard = self.state.lock().unwrap();
            if guard.auto_reduce_resolution == enabled {
                return;
            }
            guard.auto_reduce_resolution = enabled;
            Self::make_payload(&guard)
        };
        Self::save(&payload, &self.storage_path);
    }

    pub fn upsert_manual_device(&self, device: &DiscoveredDevice) {
        let payload = {
            let mut guard = self.state.lock().unwrap();
            guard.manual_devices.insert(device.id.clone());
            guard.records.insert(
                device.id.clone(),
                FavoriteDeviceRecord::from_device(device, now_epoch_ms()),
            );
            Self::make_payload(&guard)
        };
        Self::save(&payload, &self.storage_path);
    }

    pub fn remove_manual_device(&self, device_id: &str) {
        let payload = {
            let mut guard = self.state.lock().unwrap();
            let count = guard.recent.len();
            guard.recent.retain(|r| r.id != device_id);
            if !guard.manual_devices.remove(device_id) && count == guard.recent.len() {
                return;
            }
            if !guard.favorites.contains(device_id) {
                guard.records.remove(device_id);
            }
            Self::make_payload(&guard)
        };
        Self::save(&payload, &self.storage_path);
    }

    pub fn update_metadata(&self, device: &DiscoveredDevice) {
        let payload = {
            let mut guard = self.state.lock().unwrap();
            if !guard.favorites.contains(&device.id) && !guard.manual_devices.contains(&device.id) {
                return;
            }
            guard.records.insert(
                device.id.clone(),
                FavoriteDeviceRecord::from_device(device, now_epoch_ms()),
            );
            Self::make_payload(&guard)
        };
        Self::save(&payload, &self.storage_path);
    }

    pub fn toggle_favorite(&self, device_id: &str, device: Option<&DiscoveredDevice>) -> bool {
        let (starred, payload) = {
            let mut guard = self.state.lock().unwrap();
            let now_starred = if guard.favorites.remove(device_id) {
                if !guard.manual_devices.contains(device_id) {
                    guard.records.remove(device_id);
                }
                false
            } else {
                guard.favorites.insert(device_id.to_string());
                if let Some(dev) = device {
                    guard.records.insert(
                        device_id.to_string(),
                        FavoriteDeviceRecord::from_device(dev, now_epoch_ms()),
                    );
                }
                true
            };
            (now_starred, Self::make_payload(&guard))
        };
        Self::save(&payload, &self.storage_path);
        starred
    }

    fn make_payload(guard: &InnerState) -> PersistedFavoritesPayload {
        let mut ids: Vec<String> = guard.favorites.iter().cloned().collect();
        ids.sort();
        let mut manual_ids: Vec<String> = guard.manual_devices.iter().cloned().collect();
        manual_ids.sort();
        PersistedFavoritesPayload {
            ids,
            recent: guard.recent.clone(),
            records: guard.records.clone(),
            manual_ids,
            tray_only_mode: guard.tray_only_mode,
            fixed_fps: guard.fixed_fps,
            auto_reduce_resolution: guard.auto_reduce_resolution,
        }
    }

    fn load(path: &Path) -> InnerState {
        let Ok(data) = fs::read(path) else {
            return InnerState::default();
        };
        if let Ok(payload) = serde_json::from_slice::<PersistedFavoritesPayload>(&data) {
            return InnerState {
                favorites: payload.ids.into_iter().collect(),
                manual_devices: payload.manual_ids.into_iter().collect(),
                recent: payload.recent.into_iter().take(5).collect(),
                records: payload.records,
                tray_only_mode: payload.tray_only_mode,
                fixed_fps: Self::valid_fps(payload.fixed_fps),
                auto_reduce_resolution: payload.auto_reduce_resolution,
            };
        }
        if let Ok(legacy_ids) = serde_json::from_slice::<Vec<String>>(&data) {
            return InnerState {
                favorites: legacy_ids.into_iter().collect(),
                manual_devices: HashSet::new(),
                recent: Vec::new(),
                records: HashMap::new(),
                tray_only_mode: false,
                fixed_fps: 0,
                auto_reduce_resolution: false,
            };
        }
        InnerState::default()
    }

    fn save(payload: &PersistedFavoritesPayload, path: &Path) {
        if let Ok(bytes) = serde_json::to_vec_pretty(payload) {
            atomic_write_json(path, &bytes);
        }
    }
}

impl Default for FavoritesStore {
    fn default() -> Self {
        Self::new()
    }
}
