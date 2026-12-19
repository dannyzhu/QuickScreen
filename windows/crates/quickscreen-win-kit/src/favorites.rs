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
    manual_ids: Vec<String>,
    #[serde(default)]
    tray_only_mode: bool,
}

#[derive(Debug, Default)]
struct InnerState {
    favorites: HashSet<String>,
    manual_devices: HashSet<String>,
    records: HashMap<String, FavoriteDeviceRecord>,
    tray_only_mode: bool,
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
            if !guard.manual_devices.remove(device_id) {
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
            records: guard.records.clone(),
            manual_ids,
            tray_only_mode: guard.tray_only_mode,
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
                records: payload.records,
                tray_only_mode: payload.tray_only_mode,
            };
        }
        if let Ok(legacy_ids) = serde_json::from_slice::<Vec<String>>(&data) {
            return InnerState {
                favorites: legacy_ids.into_iter().collect(),
                manual_devices: HashSet::new(),
                records: HashMap::new(),
                tray_only_mode: false,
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
