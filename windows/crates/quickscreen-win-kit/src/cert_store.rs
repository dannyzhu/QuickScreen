use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

use serde::{Deserialize, Serialize};

use crate::favorites::{atomic_write_json, default_app_data_dir};
use crate::models::{DiscoveredDevice, QuickConnectResolver};

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CertTrustVerificationResult {
    FirstTrust,
    Trusted,
    Mismatch { expected: String, actual: String },
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct PersistedCertStore {
    #[serde(default, alias = "byDeviceID")]
    by_device_id: HashMap<String, String>,
    #[serde(default)]
    by_host: HashMap<String, String>,
    #[serde(default, alias = "hostToDeviceID")]
    host_to_device_id: HashMap<String, String>,
}

/// Trust-On-First-Use (TOFU) TLS certificate SHA-256 fingerprint store unified across
/// mDNS device IDs, Quick-Connect manual IDs (`manual-<host>-<port>`), and raw hosts/IPs.
pub struct TrustedDeviceCertStore {
    storage_path: PathBuf,
    store: Mutex<PersistedCertStore>,
}

impl TrustedDeviceCertStore {
    pub fn new() -> Self {
        let path = default_app_data_dir().join("trusted_certs.json");
        Self::with_path(path)
    }

    pub fn with_path(path: impl Into<PathBuf>) -> Self {
        let storage_path = path.into();
        let loaded = Self::load(&storage_path);
        Self {
            storage_path,
            store: Mutex::new(loaded),
        }
    }

    pub fn storage_path(&self) -> &Path {
        &self.storage_path
    }

    pub fn expected_fingerprint(&self, device_id: &str, host: Option<&str>) -> Option<String> {
        let canonical_id = Self::canonical_device_id(device_id);
        let resolved_host = Self::resolve_host(device_id, host);

        let guard = self.store.lock().unwrap();
        if let Some(ref cid) = canonical_id {
            if let Some(fp) = guard.by_device_id.get(cid) {
                return Some(fp.clone());
            }
        }
        if let Some(ref h) = resolved_host {
            if let Some(linked) = guard.host_to_device_id.get(h) {
                if let Some(fp) = guard.by_device_id.get(linked) {
                    return Some(fp.clone());
                }
            }
            if let Some(fp) = guard.by_host.get(h) {
                return Some(fp.clone());
            }
        }
        guard.by_device_id.get(device_id).cloned()
    }

    pub fn expected_fingerprint_for_device(&self, device: &DiscoveredDevice) -> Option<String> {
        self.expected_fingerprint(&device.id, Some(&device.host))
    }

    pub fn verify_or_trust(
        &self,
        device_id: &str,
        host: Option<&str>,
        fingerprint: &str,
    ) -> CertTrustVerificationResult {
        let normalized = Self::normalize(fingerprint);
        let canonical_id = Self::canonical_device_id(device_id);
        let resolved_host = Self::resolve_host(device_id, host);
        if (device_id.is_empty() && resolved_host.is_none()) || normalized.is_empty() {
            return CertTrustVerificationResult::FirstTrust;
        }

        let (result, snapshot) = {
            let mut guard = self.store.lock().unwrap();

            let id_expected = canonical_id
                .as_ref()
                .and_then(|cid| guard.by_device_id.get(cid))
                .cloned();
            let host_linked_id = resolved_host
                .as_ref()
                .and_then(|h| guard.host_to_device_id.get(h))
                .cloned();
            let host_expected = resolved_host.as_ref().and_then(|h| {
                if let Some(ref linked) = host_linked_id {
                    if let Some(fp) = guard.by_device_id.get(linked) {
                        return Some(fp.clone());
                    }
                }
                guard.by_host.get(h).cloned()
            });

            if let Some(existing) = id_expected.as_ref() {
                if existing != &normalized {
                    return CertTrustVerificationResult::Mismatch {
                        expected: existing.clone(),
                        actual: normalized,
                    };
                }
            }
            if let Some(existing) = host_expected.as_ref() {
                if existing != &normalized {
                    return CertTrustVerificationResult::Mismatch {
                        expected: existing.clone(),
                        actual: normalized,
                    };
                }
            }

            if id_expected.is_some() || host_expected.is_some() {
                let mut mutated = false;
                if let Some(ref cid) = canonical_id {
                    if guard.by_device_id.get(cid) != Some(&normalized) {
                        guard.by_device_id.insert(cid.clone(), normalized.clone());
                        mutated = true;
                    }
                }
                if let Some(ref h) = resolved_host {
                    if guard.by_host.get(h) != Some(&normalized) {
                        guard.by_host.insert(h.clone(), normalized.clone());
                        mutated = true;
                    }
                    if let Some(ref cid) = canonical_id {
                        if guard.host_to_device_id.get(h) != Some(cid) {
                            guard.host_to_device_id.insert(h.clone(), cid.clone());
                            mutated = true;
                        }
                    }
                }
                let snap = mutated.then(|| guard.clone());
                (CertTrustVerificationResult::Trusted, snap)
            } else {
                if let Some(ref cid) = canonical_id {
                    guard.by_device_id.insert(cid.clone(), normalized.clone());
                } else if resolved_host.is_none() && !device_id.is_empty() {
                    guard
                        .by_device_id
                        .insert(device_id.to_string(), normalized.clone());
                }
                if let Some(ref h) = resolved_host {
                    guard.by_host.insert(h.clone(), normalized.clone());
                    if let Some(ref cid) = canonical_id {
                        guard.host_to_device_id.insert(h.clone(), cid.clone());
                    }
                }
                (CertTrustVerificationResult::FirstTrust, Some(guard.clone()))
            }
        };

        if let Some(snap) = snapshot {
            Self::save(&snap, &self.storage_path);
        }
        result
    }

    pub fn verify_or_trust_device(
        &self,
        device: &DiscoveredDevice,
        fingerprint: &str,
    ) -> CertTrustVerificationResult {
        self.verify_or_trust(&device.id, Some(&device.host), fingerprint)
    }

    pub fn trust(&self, fingerprint: &str, device_id: &str, host: Option<&str>) {
        let normalized = Self::normalize(fingerprint);
        let canonical_id = Self::canonical_device_id(device_id);
        let resolved_host = Self::resolve_host(device_id, host);
        if (device_id.is_empty() && resolved_host.is_none()) || normalized.is_empty() {
            return;
        }

        let snapshot = {
            let mut guard = self.store.lock().unwrap();
            if let Some(ref cid) = canonical_id {
                guard.by_device_id.insert(cid.clone(), normalized.clone());
                let linked_hosts: Vec<String> = guard
                    .host_to_device_id
                    .iter()
                    .filter_map(|(k, v)| (v == cid).then(|| k.clone()))
                    .collect();
                for kh in linked_hosts {
                    guard.by_host.insert(kh, normalized.clone());
                }
                if let Some(ref h) = resolved_host {
                    guard.by_host.insert(h.clone(), normalized.clone());
                    guard.host_to_device_id.insert(h.clone(), cid.clone());
                }
            } else if let Some(ref h) = resolved_host {
                guard.by_host.insert(h.clone(), normalized.clone());
                if let Some(linked) = guard.host_to_device_id.get(h).cloned() {
                    guard.by_device_id.insert(linked, normalized.clone());
                }
            } else if !device_id.is_empty() {
                guard
                    .by_device_id
                    .insert(device_id.to_string(), normalized.clone());
            }
            guard.clone()
        };

        Self::save(&snapshot, &self.storage_path);
    }

    pub fn trust_device(&self, fingerprint: &str, device: &DiscoveredDevice) {
        self.trust(fingerprint, &device.id, Some(&device.host));
    }

    pub fn clear_trust(&self, device_id: &str, host: Option<&str>) {
        let canonical_id = Self::canonical_device_id(device_id);
        let resolved_host = Self::resolve_host(device_id, host);

        let snapshot = {
            let mut guard = self.store.lock().unwrap();
            if let Some(ref cid) = canonical_id {
                guard.by_device_id.remove(cid);
                let linked_hosts: Vec<String> = guard
                    .host_to_device_id
                    .iter()
                    .filter_map(|(k, v)| (v == cid).then(|| k.clone()))
                    .collect();
                for h in linked_hosts {
                    guard.host_to_device_id.remove(&h);
                    guard.by_host.remove(&h);
                }
            } else if !device_id.is_empty() {
                guard.by_device_id.remove(device_id);
            }

            if let Some(ref h) = resolved_host {
                if let Some(linked) = guard.host_to_device_id.remove(h) {
                    if canonical_id.is_none() {
                        guard.by_device_id.remove(&linked);
                    }
                }
                guard.by_host.remove(h);
            }
            guard.clone()
        };

        Self::save(&snapshot, &self.storage_path);
    }

    pub fn clear_trust_for_device(&self, device: &DiscoveredDevice) {
        self.clear_trust(&device.id, Some(&device.host));
    }

    /// Formats raw SHA-256 hex into uppercase colon-separated pairs (`AA:BB:CC:...`).
    pub fn format_fingerprint(raw: &str) -> String {
        let clean = Self::normalize(raw).to_ascii_uppercase();
        if clean.is_empty() {
            return "（无指纹）".to_string();
        }
        let bytes = clean.as_bytes();
        let mut pairs = Vec::with_capacity(bytes.len().div_ceil(2));
        for chunk in bytes.chunks(2) {
            if let Ok(s) = std::str::from_utf8(chunk) {
                pairs.push(s);
            }
        }
        pairs.join(":")
    }

    pub fn normalize(raw: &str) -> String {
        raw.trim()
            .chars()
            .filter(|c| *c != ':' && !c.is_whitespace())
            .map(|c| c.to_ascii_lowercase())
            .collect()
    }

    fn normalize_host(raw: Option<&str>) -> Option<String> {
        let trimmed = raw?.trim().to_ascii_lowercase();
        if trimmed.is_empty() {
            return None;
        }
        if !trimmed.contains(']') {
            if let Some((host_part, port_part)) = trimmed.rsplit_once(':') {
                if !port_part.is_empty() && port_part.bytes().all(|b| b.is_ascii_digit()) {
                    if host_part.is_empty() {
                        return None;
                    }
                    return Some(host_part.to_string());
                }
            }
        }
        Some(trimmed)
    }

    fn canonical_device_id(device_id: &str) -> Option<String> {
        let trimmed = device_id.trim();
        if trimmed.is_empty() {
            return None;
        }
        if Self::extract_host_from_alias_id(trimmed).is_some() {
            return None;
        }
        Some(trimmed.to_string())
    }

    fn resolve_host(device_id: &str, host: Option<&str>) -> Option<String> {
        if let Some(explicit) = Self::normalize_host(host) {
            return Some(explicit);
        }
        Self::extract_host_from_alias_id(device_id)
    }

    fn extract_host_from_alias_id(device_id: &str) -> Option<String> {
        let trimmed = device_id.trim().to_ascii_lowercase();
        if trimmed.is_empty() {
            return None;
        }
        if let Some(remainder) = trimmed.strip_prefix("manual-") {
            if let Some((host_part, port_part)) = remainder.rsplit_once('-') {
                if !port_part.is_empty() && port_part.bytes().all(|b| b.is_ascii_digit()) {
                    return (!host_part.is_empty()).then(|| host_part.to_string());
                }
            }
            return (!remainder.is_empty()).then(|| remainder.to_string());
        }
        if let Some(remainder) = trimmed.strip_prefix("bonjour-") {
            return Self::normalize_host(Some(remainder));
        }
        if let Some(candidate) = Self::normalize_host(Some(&trimmed)) {
            if QuickConnectResolver::parse_ipv4(&candidate).is_some() {
                return Some(candidate);
            }
        }
        None
    }

    fn load(path: &Path) -> PersistedCertStore {
        let Ok(data) = fs::read(path) else {
            return PersistedCertStore::default();
        };
        if let Ok(modern) = serde_json::from_slice::<PersistedCertStore>(&data) {
            return modern;
        }
        if let Ok(legacy) = serde_json::from_slice::<HashMap<String, String>>(&data) {
            let mut ids = HashMap::new();
            let mut hosts = HashMap::new();
            for (k, v) in legacy {
                let norm = Self::normalize(&v);
                if let Some(h) = Self::extract_host_from_alias_id(&k) {
                    hosts.insert(h, norm);
                } else {
                    ids.insert(k, norm);
                }
            }
            return PersistedCertStore {
                by_device_id: ids,
                by_host: hosts,
                host_to_device_id: HashMap::new(),
            };
        }
        PersistedCertStore::default()
    }

    fn save(store: &PersistedCertStore, path: &Path) {
        if let Ok(bytes) = serde_json::to_vec_pretty(store) {
            atomic_write_json(path, &bytes);
        }
    }
}

impl Default for TrustedDeviceCertStore {
    fn default() -> Self {
        Self::new()
    }
}
