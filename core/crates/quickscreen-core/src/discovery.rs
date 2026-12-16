use std::collections::HashMap;
use std::net::{IpAddr, Ipv4Addr};
use std::time::Duration;

use mdns_sd::{ServiceDaemon, ServiceEvent, ServiceInfo};
use serde::{Deserialize, Serialize};
use thiserror::Error;

pub const MDNS_SERVICE_TYPE: &str = "_quickscreen._tcp.local.";

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PreemptionPolicy {
    LastWins,
    FirstLocked,
}

impl PreemptionPolicy {
    pub fn as_txt_value(self) -> &'static str {
        match self {
            Self::LastWins => "last",
            Self::FirstLocked => "lock",
        }
    }

    pub fn from_txt_value(val: &str) -> Result<Self, DiscoveryError> {
        match val {
            "last" | "last_wins" => Ok(Self::LastWins),
            "lock" | "first_locked" => Ok(Self::FirstLocked),
            other => Err(DiscoveryError::InvalidTxtField {
                field: "preempt",
                value: other.to_string(),
            }),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Error)]
pub enum DiscoveryError {
    #[error("missing required mDNS TXT field '{0}'")]
    MissingTxtField(&'static str),
    #[error("invalid mDNS TXT field '{field}': '{value}'")]
    InvalidTxtField { field: &'static str, value: String },
    #[error("mDNS daemon error: {0}")]
    Daemon(String),
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TvServiceInfo {
    pub protocol_version: u8,
    pub device_id: String,
    pub room_name: String,
    pub custom_broadcast_name: Option<String>,
    pub org_name: String,
    pub codecs: Vec<String>,
    pub max_res: String,
    pub pin_required: bool,
    pub busy: bool,
    pub preemption_policy: PreemptionPolicy,
    pub software_version: String,
    pub ip: Ipv4Addr,
    pub port: u16,
}

impl TvServiceInfo {
    pub fn effective_broadcast_name(&self) -> &str {
        self.custom_broadcast_name
            .as_deref()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or(&self.room_name)
    }

    pub fn to_txt_properties(&self) -> HashMap<String, String> {
        let mut map = HashMap::with_capacity(10);
        map.insert("v".to_string(), self.protocol_version.to_string());
        map.insert("id".to_string(), self.device_id.clone());
        map.insert("room".to_string(), self.room_name.clone());
        map.insert("org".to_string(), self.org_name.clone());
        map.insert("codecs".to_string(), self.codecs.join(","));
        map.insert("max_res".to_string(), self.max_res.clone());
        map.insert(
            "pin".to_string(),
            if self.pin_required { "1" } else { "0" }.to_string(),
        );
        map.insert(
            "busy".to_string(),
            if self.busy { "1" } else { "0" }.to_string(),
        );
        map.insert(
            "preempt".to_string(),
            self.preemption_policy.as_txt_value().to_string(),
        );
        map.insert("ver".to_string(), self.software_version.clone());
        map
    }

    pub fn from_txt_properties(
        txt: &HashMap<String, String>,
        ip: Ipv4Addr,
        port: u16,
    ) -> Result<Self, DiscoveryError> {
        let protocol_version = txt
            .get("v")
            .ok_or(DiscoveryError::MissingTxtField("v"))?
            .parse::<u8>()
            .map_err(|_| DiscoveryError::InvalidTxtField {
                field: "v",
                value: txt.get("v").cloned().unwrap_or_default(),
            })?;

        let device_id = txt
            .get("id")
            .filter(|s| !s.is_empty())
            .cloned()
            .ok_or(DiscoveryError::MissingTxtField("id"))?;

        let room_name = txt
            .get("room")
            .cloned()
            .ok_or(DiscoveryError::MissingTxtField("room"))?;

        let org_name = txt.get("org").cloned().unwrap_or_default();
        let codecs = txt
            .get("codecs")
            .map(|s| {
                s.split(',')
                    .map(str::trim)
                    .filter(|c| !c.is_empty())
                    .map(ToString::to_string)
                    .collect()
            })
            .unwrap_or_else(|| vec!["h264".to_string()]);

        let max_res = txt
            .get("max_res")
            .cloned()
            .unwrap_or_else(|| "1920x1080@60".to_string());

        let pin_required = parse_bool_flag(txt.get("pin"), "pin", false)?;
        let busy = parse_bool_flag(txt.get("busy"), "busy", false)?;
        let preemption_policy = match txt.get("preempt") {
            Some(v) => PreemptionPolicy::from_txt_value(v)?,
            None => PreemptionPolicy::LastWins,
        };
        let software_version = txt
            .get("ver")
            .cloned()
            .unwrap_or_else(|| "1.0.0".to_string());

        Ok(Self {
            protocol_version,
            device_id,
            room_name,
            custom_broadcast_name: None,
            org_name,
            codecs,
            max_res,
            pin_required,
            busy,
            preemption_policy,
            software_version,
            ip,
            port,
        })
    }
}

fn parse_bool_flag(
    val: Option<&String>,
    field: &'static str,
    default: bool,
) -> Result<bool, DiscoveryError> {
    match val.map(String::as_str) {
        None => Ok(default),
        Some("1") | Some("true") => Ok(true),
        Some("0") | Some("false") => Ok(false),
        Some(other) => Err(DiscoveryError::InvalidTxtField {
            field,
            value: other.to_string(),
        }),
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DiscoveryEvent {
    Resolved(TvServiceInfo),
    Removed(String),
}

pub struct MdnsBroadcaster {
    daemon: ServiceDaemon,
    current_fullname: Option<String>,
    current_info: Option<TvServiceInfo>,
}

impl MdnsBroadcaster {
    pub fn new() -> Result<Self, DiscoveryError> {
        let daemon = ServiceDaemon::new().map_err(|e| DiscoveryError::Daemon(e.to_string()))?;
        Ok(Self {
            daemon,
            current_fullname: None,
            current_info: None,
        })
    }

    pub fn current_fullname(&self) -> Option<&str> {
        self.current_fullname.as_deref()
    }

    pub fn register(&mut self, info: &TvServiceInfo) -> Result<(), DiscoveryError> {
        if let Some(old_fullname) = self.current_fullname.take() {
            if let Ok(rx) = self.daemon.unregister(&old_fullname) {
                let _ = rx.recv_timeout(Duration::from_millis(200));
            }
        }

        let host_label: String = info
            .device_id
            .chars()
            .filter(|c| c.is_ascii_alphanumeric() || *c == '-')
            .collect();
        let host_name = if host_label.is_empty() {
            "quickscreen-tv.local.".to_string()
        } else {
            format!("{host_label}.local.")
        };

        let instance_name = info.effective_broadcast_name();
        let props = info.to_txt_properties();
        let service_info = if info.ip.is_loopback() || info.ip.is_unspecified() {
            ServiceInfo::new(
                MDNS_SERVICE_TYPE,
                instance_name,
                &host_name,
                "",
                info.port,
                props,
            )
            .map_err(|e| DiscoveryError::Daemon(e.to_string()))?
            .enable_addr_auto()
        } else {
            ServiceInfo::new(
                MDNS_SERVICE_TYPE,
                instance_name,
                &host_name,
                IpAddr::V4(info.ip),
                info.port,
                props,
            )
            .map_err(|e| DiscoveryError::Daemon(e.to_string()))?
        };

        let fullname = service_info.get_fullname().to_string();
        self.daemon
            .register(service_info)
            .map_err(|e| DiscoveryError::Daemon(e.to_string()))?;

        self.current_fullname = Some(fullname);
        self.current_info = Some(info.clone());
        Ok(())
    }

    pub fn update_room_name(&mut self, new_room_name: &str) -> Result<(), DiscoveryError> {
        let mut updated = self
            .current_info
            .clone()
            .ok_or_else(|| DiscoveryError::Daemon("no service registered yet".to_string()))?;
        updated.room_name = new_room_name.to_string();
        self.register(&updated)
    }

    pub fn shutdown(mut self) -> Result<(), DiscoveryError> {
        if let Some(fullname) = self.current_fullname.take() {
            if let Ok(rx) = self.daemon.unregister(&fullname) {
                let _ = rx.recv_timeout(Duration::from_millis(200));
            }
        }
        if let Ok(rx) = self.daemon.shutdown() {
            let _ = rx.recv_timeout(Duration::from_millis(200));
        }
        Ok(())
    }
}

pub struct MdnsBrowser {
    daemon: ServiceDaemon,
    receiver: mdns_sd::Receiver<ServiceEvent>,
}

impl MdnsBrowser {
    pub fn new() -> Result<Self, DiscoveryError> {
        let daemon = ServiceDaemon::new().map_err(|e| DiscoveryError::Daemon(e.to_string()))?;
        let receiver = daemon
            .browse(MDNS_SERVICE_TYPE)
            .map_err(|e| DiscoveryError::Daemon(e.to_string()))?;
        Ok(Self { daemon, receiver })
    }

    pub fn recv_timeout(&self, timeout: Duration) -> Option<DiscoveryEvent> {
        let deadline = std::time::Instant::now() + timeout;
        loop {
            let remaining = deadline.saturating_duration_since(std::time::Instant::now());
            if remaining.is_zero() {
                return None;
            }
            match self.receiver.recv_timeout(remaining) {
                Ok(ServiceEvent::ServiceResolved(info)) => {
                    let mut txt = HashMap::new();
                    for prop in info.get_properties().iter() {
                        txt.insert(prop.key().to_string(), prop.val_str().to_string());
                    }
                    let ip = info
                        .get_addresses_v4()
                        .into_iter()
                        .copied()
                        .find(|addr| !addr.is_loopback())
                        .or_else(|| info.get_addresses_v4().into_iter().next().copied())
                        .unwrap_or(Ipv4Addr::LOCALHOST);
                    if let Ok(parsed) =
                        TvServiceInfo::from_txt_properties(&txt, ip, info.get_port())
                    {
                        return Some(DiscoveryEvent::Resolved(parsed));
                    }
                }
                Ok(ServiceEvent::ServiceRemoved(_, fullname)) => {
                    return Some(DiscoveryEvent::Removed(fullname));
                }
                Ok(_) => continue,
                Err(_) => return None,
            }
        }
    }

    pub fn shutdown(self) -> Result<(), DiscoveryError> {
        let _ = self.daemon.stop_browse(MDNS_SERVICE_TYPE);
        if let Ok(rx) = self.daemon.shutdown() {
            let _ = rx.recv_timeout(Duration::from_millis(200));
        }
        Ok(())
    }
}
