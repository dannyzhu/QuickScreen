use std::collections::{HashMap, HashSet};
use std::net::Ipv4Addr;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use mdns_sd::{ServiceDaemon, ServiceEvent};
use tokio::sync::broadcast;
use tokio::task::JoinHandle;

use crate::bootstrap_probe::{
    fetch_bootstrap_metadata_with_port, BootstrapProbeMetadata, DEFAULT_BOOTSTRAP_PROBE_TIMEOUT,
};
use crate::favorites::FavoritesStore;
use crate::models::{DiscoveredDevice, FavoriteDeviceRecord, QuickScreenDefaults};

#[derive(Debug, Clone)]
pub struct DiscoverySnapshot {
    pub devices: Vec<DiscoveredDevice>,
    pub offline_favorites: Vec<FavoriteDeviceRecord>,
    pub starred_device_ids: Vec<String>,
    pub is_scanning: bool,
}

#[derive(Default)]
struct RegistryInner {
    device_map: HashMap<String, DiscoveredDevice>,
    /// Maps stable mDNS service fullname to resolved `DiscoveredDevice.id`.
    service_key_to_device_id: HashMap<String, String>,
    unicast_probed_device_ids: HashSet<String>,
    devices: Vec<DiscoveredDevice>,
    offline_favorites: Vec<FavoriteDeviceRecord>,
    starred_device_ids: HashSet<String>,
    is_scanning: bool,
}

struct MdnsHandle {
    daemon: ServiceDaemon,
    task: JoinHandle<()>,
}

pub struct DeviceDiscoveryRegistry {
    favorites: Arc<FavoritesStore>,
    inner: Mutex<RegistryInner>,
    mdns_handle: Mutex<Option<MdnsHandle>>,
    probe_task: Mutex<Option<JoinHandle<()>>>,
    change_tx: broadcast::Sender<()>,
}

impl DeviceDiscoveryRegistry {
    pub fn new(favorites: Arc<FavoritesStore>) -> Self {
        let (change_tx, _) = broadcast::channel(64);
        let mut inner = RegistryInner::default();
        for record in favorites.manual_records() {
            inner
                .device_map
                .insert(record.id.clone(), record.to_discovered_device());
        }
        Self::rebuild_sorted_list_locked(&mut inner, &favorites);

        Self {
            favorites,
            inner: Mutex::new(inner),
            mdns_handle: Mutex::new(None),
            probe_task: Mutex::new(None),
            change_tx,
        }
    }

    pub fn favorites(&self) -> &Arc<FavoritesStore> {
        &self.favorites
    }

    pub fn subscribe_changes(&self) -> broadcast::Receiver<()> {
        self.change_tx.subscribe()
    }

    fn notify_change(&self) {
        let _ = self.change_tx.send(());
    }

    pub fn snapshot(&self) -> DiscoverySnapshot {
        let guard = self.inner.lock().unwrap();
        let mut starred: Vec<String> = guard.starred_device_ids.iter().cloned().collect();
        starred.sort();
        DiscoverySnapshot {
            devices: guard.devices.clone(),
            offline_favorites: guard.offline_favorites.clone(),
            starred_device_ids: starred,
            is_scanning: guard.is_scanning,
        }
    }

    pub fn devices(&self) -> Vec<DiscoveredDevice> {
        self.inner.lock().unwrap().devices.clone()
    }

    pub fn offline_favorites(&self) -> Vec<FavoriteDeviceRecord> {
        self.inner.lock().unwrap().offline_favorites.clone()
    }

    pub fn starred_device_ids(&self) -> HashSet<String> {
        self.inner.lock().unwrap().starred_device_ids.clone()
    }

    pub fn is_scanning(&self) -> bool {
        self.inner.lock().unwrap().is_scanning
    }

    pub fn unicast_probed_ids(&self) -> HashSet<String> {
        self.inner.lock().unwrap().unicast_probed_device_ids.clone()
    }

    pub fn has_active_mdns_service(&self, device_id: &str) -> bool {
        self.inner
            .lock()
            .unwrap()
            .service_key_to_device_id
            .values()
            .any(|v| v == device_id)
    }

    pub fn is_favorite(&self, device_id: &str) -> bool {
        self.inner
            .lock()
            .unwrap()
            .starred_device_ids
            .contains(device_id)
    }

    /// Real-time favorite star toggle: updates persistence, re-sorts online devices
    /// and offline favorites immediately, and broadcasts change notification.
    pub fn toggle_favorite(&self, device_id: &str) -> bool {
        let starred = {
            let mut guard = self.inner.lock().unwrap();
            let device = guard.device_map.get(device_id).cloned();
            let now_starred = self.favorites.toggle_favorite(device_id, device.as_ref());
            Self::rebuild_sorted_list_locked(&mut guard, &self.favorites);
            now_starred
        };
        self.notify_change();
        starred
    }

    /// Resolves ONLY the explicitly selected device ID from currently online devices.
    /// NEVER silently falls back to `devices.first()` if the chosen TV goes offline.
    pub fn resolve_locked_device(&self, id: Option<&str>) -> Option<DiscoveredDevice> {
        let id = id?;
        self.inner.lock().unwrap().device_map.get(id).cloned()
    }

    /// Single-online-TV auto-selection:
    /// - When `selected_device_id` is `Some(id)`: strictly calls `resolve_locked_device` (never falls back!).
    /// - When `selected_device_id` is `None` and exactly 1 online TV exists: auto-selects it!
    /// - Otherwise `None`.
    pub fn resolved_target_device(
        &self,
        selected_device_id: Option<&str>,
    ) -> Option<DiscoveredDevice> {
        if let Some(id) = selected_device_id {
            return self.resolve_locked_device(Some(id));
        }
        let guard = self.inner.lock().unwrap();
        if guard.devices.len() == 1 {
            guard.devices.first().cloned()
        } else {
            None
        }
    }

    pub fn find_device_matching(&self, host: &str, port: u16) -> Option<DiscoveredDevice> {
        let normalized = host.trim();
        let guard = self.inner.lock().unwrap();
        if let Some(online) = guard
            .devices
            .iter()
            .find(|d| d.host == normalized && d.port == port)
        {
            return Some(online.clone());
        }
        guard
            .offline_favorites
            .iter()
            .find(|f| f.host == normalized && f.port == port)
            .map(FavoriteDeviceRecord::to_discovered_device)
    }

    pub fn upsert(&self, device: DiscoveredDevice) {
        {
            let mut guard = self.inner.lock().unwrap();
            self.favorites.update_metadata(&device);
            guard.device_map.insert(device.id.clone(), device);
            Self::rebuild_sorted_list_locked(&mut guard, &self.favorites);
        }
        self.notify_change();
    }

    pub fn upsert_manual_device(&self, device: DiscoveredDevice) {
        self.favorites.upsert_manual_device(&device);
        self.upsert(device);
    }

    pub fn upsert_mdns_device(&self, device: DiscoveredDevice, service_key: String) {
        {
            let mut guard = self.inner.lock().unwrap();
            guard
                .service_key_to_device_id
                .insert(service_key, device.id.clone());
            self.favorites.update_metadata(&device);
            guard.device_map.insert(device.id.clone(), device);
            Self::rebuild_sorted_list_locked(&mut guard, &self.favorites);
        }
        self.notify_change();
    }

    pub fn upsert_unicast_probed_device(&self, device: DiscoveredDevice) {
        {
            let mut guard = self.inner.lock().unwrap();
            guard.unicast_probed_device_ids.insert(device.id.clone());
            self.favorites.update_metadata(&device);
            guard.device_map.insert(device.id.clone(), device);
            Self::rebuild_sorted_list_locked(&mut guard, &self.favorites);
        }
        self.notify_change();
    }

    pub fn remove_unicast_probed_device(&self, device_id: &str) {
        let changed = {
            let mut guard = self.inner.lock().unwrap();
            guard.unicast_probed_device_ids.remove(device_id);
            let still_mdns = guard
                .service_key_to_device_id
                .values()
                .any(|v| v == device_id);
            if !still_mdns && !self.favorites.is_manual_device(device_id) {
                let removed = guard.device_map.remove(device_id).is_some();
                if removed {
                    Self::rebuild_sorted_list_locked(&mut guard, &self.favorites);
                }
                removed
            } else {
                false
            }
        };
        if changed {
            self.notify_change();
        }
    }

    pub fn remove_mdns_service(&self, service_key: &str) {
        let changed = {
            let mut guard = self.inner.lock().unwrap();
            let Some(device_id) = guard.service_key_to_device_id.remove(service_key) else {
                return;
            };
            let still_referenced = guard
                .service_key_to_device_id
                .values()
                .any(|v| v == &device_id);
            if still_referenced || guard.unicast_probed_device_ids.contains(&device_id) {
                false
            } else {
                if self.favorites.is_manual_device(&device_id) {
                    if let Some(manual_record) = self.favorites.record(&device_id) {
                        guard
                            .device_map
                            .insert(device_id, manual_record.to_discovered_device());
                    }
                } else {
                    guard.device_map.remove(&device_id);
                }
                Self::rebuild_sorted_list_locked(&mut guard, &self.favorites);
                true
            }
        };
        if changed {
            self.notify_change();
        }
    }

    pub fn remove(&self, device_id: &str) {
        {
            let mut guard = self.inner.lock().unwrap();
            guard.device_map.remove(device_id);
            guard
                .service_key_to_device_id
                .retain(|_, v| v != device_id);
            guard.unicast_probed_device_ids.remove(device_id);
            self.favorites.remove_manual_device(device_id);
            Self::rebuild_sorted_list_locked(&mut guard, &self.favorites);
        }
        self.notify_change();
    }

    pub fn start_mdns_scan(self: &Arc<Self>) -> Result<(), String> {
        let mut handle_guard = self.mdns_handle.lock().unwrap();
        if handle_guard.is_some() {
            return Ok(());
        }

        let daemon = ServiceDaemon::new().map_err(|e| format!("mDNS daemon error: {e}"))?;
        let receiver = daemon
            .browse(QuickScreenDefaults::MDNS_SERVICE_TYPE)
            .map_err(|e| format!("mDNS browse error: {e}"))?;

        self.inner.lock().unwrap().is_scanning = true;
        self.notify_change();

        let registry = Arc::clone(self);
        let task = tokio::task::spawn_blocking(move || {
            while let Ok(event) = receiver.recv() {
                match event {
                    ServiceEvent::ServiceResolved(info) => {
                        let mut txt = HashMap::new();
                        for prop in info.get_properties().iter() {
                            txt.insert(prop.key().to_string(), prop.val_str().to_string());
                        }
                        let ip = select_best_mdns_ipv4(
                            info.get_addresses_v4().into_iter().copied(),
                            info.get_port(),
                        );
                        let Some(ip) = ip else {
                            continue;
                        };
                        let fullname = info.get_fullname().to_string();
                        let instance_name = fullname
                            .split('.')
                            .next()
                            .unwrap_or(&fullname)
                            .to_string();
                        if let Ok(device) = DiscoveredDevice::from_mdns(
                            &instance_name,
                            &ip.to_string(),
                            info.get_port(),
                            &txt,
                        ) {
                            registry.upsert_mdns_device(device, fullname);
                        }
                    }
                    ServiceEvent::ServiceRemoved(_, fullname) => {
                        registry.remove_mdns_service(&fullname);
                    }
                    ServiceEvent::SearchStopped(_) => {
                        break;
                    }
                    _ => {}
                }
            }
            registry.inner.lock().unwrap().is_scanning = false;
            registry.notify_change();
        });

        *handle_guard = Some(MdnsHandle { daemon, task });
        Ok(())
    }

    pub fn stop_mdns_scan(&self) {
        let taken = self.mdns_handle.lock().unwrap().take();
        if let Some(handle) = taken {
            let _ = handle.daemon.stop_browse(QuickScreenDefaults::MDNS_SERVICE_TYPE);
            if let Ok(rx) = handle.daemon.shutdown() {
                let _ = rx.recv_timeout(Duration::from_millis(200));
            }
            handle.task.abort();
        }
        self.inner.lock().unwrap().is_scanning = false;
        self.notify_change();
    }

    /// Probes offline favorites and previously unicast-probed devices once via direct TCP HTTP
    /// `GET /api/v1/bootstrap` on `bootstrap_port` (default 9980, 700ms timeout, no proxy).
    pub async fn probe_offline_favorites_once(
        &self,
        active_target_device_id: Option<&str>,
        bootstrap_port: u16,
        probe_timeout: Duration,
    ) {
        let mut freshly_probed_ids = HashSet::new();

        let mut candidates = self.offline_favorites();
        for recent in self.favorites.recent_connections() {
            if !candidates.iter().any(|r| r.id == recent.id) {
                candidates.push(recent);
            }
        }
        // Bound concurrency, so an unreachable TV cannot serialize the entire list.
        for group in candidates.chunks(5) {
            let mut probes = tokio::task::JoinSet::new();
            for fav in group {
                if self.resolve_locked_device(Some(&fav.id)).is_some()
                    || active_target_device_id == Some(&fav.id) { continue; }
                let fav = fav.clone();
                probes.spawn(async move {
                    let meta = fetch_bootstrap_metadata_with_port(
                        &fav.host, fav.web_port.unwrap_or(bootstrap_port), probe_timeout
                    ).await;
                    (fav, meta)
                });
            }
            while let Some(result) = probes.join_next().await {
                let Ok((fav, Some(parsed))) = result else { continue };
                if !Self::probed_id_matches(&parsed, &fav.id)
                    || self.resolve_locked_device(Some(&fav.id)).is_some() { continue; }
                let probed = parsed.resolve_probed_favorite_device(&fav);
                freshly_probed_ids.insert(probed.id.clone());
                self.upsert_unicast_probed_device(probed);
            }
        }

        let probed_snapshot: Vec<String> = self.unicast_probed_ids().into_iter().collect();
        for id in probed_snapshot {
            if freshly_probed_ids.contains(&id) {
                continue;
            }
            if self.has_active_mdns_service(&id) || active_target_device_id == Some(id.as_str()) {
                continue;
            }
            let Some(dev) = self.resolve_locked_device(Some(&id)) else {
                continue;
            };
            let parsed =
                fetch_bootstrap_metadata_with_port(&dev.host, dev.web_port.unwrap_or(bootstrap_port), probe_timeout).await;
            if self.has_active_mdns_service(&id) || active_target_device_id == Some(id.as_str()) {
                continue;
            }
            if let Some(parsed) = parsed {
                if Self::probed_id_matches(&parsed, &id) {
                    let record = FavoriteDeviceRecord::from_device(&dev, 0);
                    let refreshed = parsed.resolve_probed_favorite_device(&record);
                    self.upsert_unicast_probed_device(refreshed);
                } else {
                    self.remove_unicast_probed_device(&id);
                }
            } else {
                self.remove_unicast_probed_device(&id);
            }
        }
    }

    pub fn start_offline_favorites_probe_loop<F>(
        self: &Arc<Self>,
        interval: Duration,
        bootstrap_port: u16,
        active_target_provider: F,
    ) where
        F: Fn() -> Option<String> + Send + Sync + 'static,
    {
        self.stop_offline_favorites_probe_loop();
        let registry = Arc::clone(self);
        let handle = tokio::spawn(async move {
            loop {
                let active_id = active_target_provider();
                registry
                    .probe_offline_favorites_once(
                        active_id.as_deref(),
                        bootstrap_port,
                        DEFAULT_BOOTSTRAP_PROBE_TIMEOUT,
                    )
                    .await;
                tokio::time::sleep(interval).await;
            }
        });
        *self.probe_task.lock().unwrap() = Some(handle);
    }

    pub fn stop_offline_favorites_probe_loop(&self) {
        if let Some(handle) = self.probe_task.lock().unwrap().take() {
            handle.abort();
        }
    }

    fn probed_id_matches(parsed: &BootstrapProbeMetadata, expected_id: &str) -> bool {
        match parsed.device_id.as_deref().map(str::trim) {
            None | Some("") => false,
            Some(parsed_id) => parsed_id == expected_id,
        }
    }

    fn rebuild_sorted_list_locked(inner: &mut RegistryInner, favorites: &FavoritesStore) {
        let favs = favorites.starred_device_ids();
        let mut sorted: Vec<DiscoveredDevice> = inner.device_map.values().cloned().collect();
        sorted.sort_by(|lhs, rhs| {
            let lhs_fav = favs.contains(&lhs.id);
            let rhs_fav = favs.contains(&rhs.id);
            rhs_fav
                .cmp(&lhs_fav)
                .then_with(|| {
                    lhs.room_name
                        .to_lowercase()
                        .cmp(&rhs.room_name.to_lowercase())
                })
                .then_with(|| lhs.room_name.cmp(&rhs.room_name))
                .then_with(|| lhs.id.cmp(&rhs.id))
        });

        inner.starred_device_ids = favs;
        inner.devices = sorted;
        inner.offline_favorites = favorites
            .favorite_records()
            .into_iter()
            .filter(|rec| !inner.device_map.contains_key(&rec.id))
            .collect();
    }
}

impl Drop for DeviceDiscoveryRegistry {
    fn drop(&mut self) {
        self.stop_offline_favorites_probe_loop();
        self.stop_mdns_scan();
    }
}

/// Scores candidate IPv4 addresses returned by mDNS for a multi-NIC host and selects the most
/// directly reachable LAN address, preferring addresses in the same `/24` or `/16` subnet as
/// the OS-chosen outbound local IP, and deprioritizing link-local (`169.254.x.x`), loopback,
/// and QEMU emulator internal NAT (`10.0.2.x`) addresses.
pub(crate) fn select_best_mdns_ipv4<I>(addrs: I, port: u16) -> Option<Ipv4Addr>
where
    I: IntoIterator<Item = Ipv4Addr>,
{
    let candidates: Vec<Ipv4Addr> = addrs.into_iter().collect();
    if candidates.is_empty() {
        return None;
    }
    if candidates.len() == 1 {
        return Some(candidates[0]);
    }

    let probe_port = if port == 0 { 9870 } else { port };
    candidates
        .into_iter()
        .max_by_key(|&ip| {
            let local = probe_local_ipv4_for_target(ip, probe_port);
            score_mdns_ipv4(ip, local)
        })
}

fn probe_local_ipv4_for_target(target: Ipv4Addr, port: u16) -> Option<Ipv4Addr> {
    let sock = std::net::UdpSocket::bind((Ipv4Addr::UNSPECIFIED, 0)).ok()?;
    sock.connect((target, port)).ok()?;
    match sock.local_addr().ok()?.ip() {
        std::net::IpAddr::V4(v4) => Some(v4),
        _ => None,
    }
}

fn score_mdns_ipv4(candidate: Ipv4Addr, local_route_ip: Option<Ipv4Addr>) -> (i32, u32) {
    let oct = candidate.octets();
    let mut score = 0i32;

    if candidate.is_loopback() || candidate.is_unspecified() {
        score -= 1000;
    } else if candidate.is_link_local() {
        score -= 500;
    } else if oct[0] == 10 && oct[1] == 0 && oct[2] == 2 {
        // QEMU/Android Emulator guest NAT address (10.0.2.x) is unreachable from LAN peers.
        score -= 400;
    } else if candidate.is_private() {
        score += 100;
    }

    if let Some(local) = local_route_ip {
        let loc = local.octets();
        if !local.is_loopback() {
            score += 50;
            if loc[0] == oct[0] && loc[1] == oct[1] && loc[2] == oct[2] {
                score += 500;
            } else if loc[0] == oct[0] && loc[1] == oct[1] {
                score += 200;
            }
        }
    }

    // Deterministic tie-breaker (avoid random HashSet iteration order).
    (score, u32::from(candidate))
}

#[cfg(test)]
mod mdns_ip_tests {
    use super::*;

    #[test]
    fn prefers_same_subnet_lan_over_qemu_nat_and_link_local() {
        let lan = Ipv4Addr::new(192, 168, 6, 105);
        let qemu = Ipv4Addr::new(10, 0, 2, 15);
        let link_local = Ipv4Addr::new(169, 254, 12, 34);
        let local_vm = Some(Ipv4Addr::new(192, 168, 6, 106));

        assert!(score_mdns_ipv4(lan, local_vm) > score_mdns_ipv4(qemu, local_vm));
        assert!(score_mdns_ipv4(lan, local_vm) > score_mdns_ipv4(link_local, local_vm));
        assert!(
            score_mdns_ipv4(Ipv4Addr::new(192, 168, 8, 50), local_vm)
                > score_mdns_ipv4(qemu, local_vm)
        );
    }

    #[test]
    fn prefers_exact_slash24_match_over_other_private_subnet() {
        let same_24 = Ipv4Addr::new(192, 168, 6, 105);
        let other_24 = Ipv4Addr::new(192, 168, 8, 105);
        let local_vm = Some(Ipv4Addr::new(192, 168, 6, 106));

        assert!(score_mdns_ipv4(same_24, local_vm) > score_mdns_ipv4(other_24, local_vm));
    }
}
