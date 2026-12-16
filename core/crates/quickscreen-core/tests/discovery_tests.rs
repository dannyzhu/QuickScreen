use std::collections::HashMap;
use std::net::Ipv4Addr;
use std::time::{Duration, Instant};

use quickscreen_core::discovery::{
    DiscoveryError, DiscoveryEvent, MdnsBroadcaster, MdnsBrowser, PreemptionPolicy, TvServiceInfo,
    MDNS_SERVICE_TYPE,
};
use quickscreen_core::DEFAULT_CONTROL_PORT;

#[test]
fn encodes_and_decodes_all_spec_mdns_txt_keys() {
    assert_eq!(MDNS_SERVICE_TYPE, "_quickscreen._tcp.local.");

    let info = TvServiceInfo {
        protocol_version: 1,
        device_id: "qs-8f4a21c9".to_string(),
        room_name: "302 观澜会议室".to_string(),
        custom_broadcast_name: None,
        org_name: "Wujie Studio".to_string(),
        codecs: vec!["h265".to_string(), "h264".to_string()],
        max_res: "3840x2160@60".to_string(),
        pin_required: true,
        busy: false,
        preemption_policy: PreemptionPolicy::LastWins,
        software_version: "1.0.0".to_string(),
        ip: Ipv4Addr::new(192, 168, 1, 88),
        port: DEFAULT_CONTROL_PORT,
    };

    let txt = info.to_txt_properties();
    assert_eq!(txt.get("v").map(String::as_str), Some("1"));
    assert_eq!(txt.get("id").map(String::as_str), Some("qs-8f4a21c9"));
    assert_eq!(txt.get("room").map(String::as_str), Some("302 观澜会议室"));
    assert_eq!(txt.get("org").map(String::as_str), Some("Wujie Studio"));
    assert_eq!(txt.get("codecs").map(String::as_str), Some("h265,h264"));
    assert_eq!(txt.get("max_res").map(String::as_str), Some("3840x2160@60"));
    assert_eq!(txt.get("pin").map(String::as_str), Some("1"));
    assert_eq!(txt.get("busy").map(String::as_str), Some("0"));
    assert_eq!(txt.get("preempt").map(String::as_str), Some("last"));
    assert_eq!(txt.get("ver").map(String::as_str), Some("1.0.0"));

    let decoded = TvServiceInfo::from_txt_properties(
        &txt,
        Ipv4Addr::new(192, 168, 1, 88),
        DEFAULT_CONTROL_PORT,
    )
    .expect("TXT properties should decode");
    assert_eq!(decoded, info);
}

#[test]
fn decodes_first_locked_policy_and_rejects_missing_required_fields() {
    let mut txt = HashMap::new();
    txt.insert("v".into(), "1".into());
    txt.insert("id".into(), "qs-lock01".into());
    txt.insert("room".into(), "Boardroom A".into());
    txt.insert("org".into(), "Acme".into());
    txt.insert("codecs".into(), "h264".into());
    txt.insert("max_res".into(), "1920x1080@60".into());
    txt.insert("pin".into(), "0".into());
    txt.insert("busy".into(), "1".into());
    txt.insert("preempt".into(), "lock".into());
    txt.insert("ver".into(), "1.2.3".into());

    let decoded = TvServiceInfo::from_txt_properties(&txt, Ipv4Addr::new(10, 0, 0, 5), 9870)
        .expect("valid lock TXT");
    assert_eq!(decoded.preemption_policy, PreemptionPolicy::FirstLocked);
    assert!(decoded.busy);
    assert!(!decoded.pin_required);

    txt.remove("id");
    assert_eq!(
        TvServiceInfo::from_txt_properties(&txt, Ipv4Addr::new(10, 0, 0, 5), 9870),
        Err(DiscoveryError::MissingTxtField("id"))
    );
}

#[test]
fn broadcasts_discovers_and_dynamically_reregisters_room_name_over_mdns() {
    let unique_id = format!("qs-test-{}", std::process::id());
    let initial = TvServiceInfo {
        protocol_version: 1,
        device_id: unique_id.clone(),
        room_name: format!("RoomAlpha-{}", std::process::id()),
        custom_broadcast_name: None,
        org_name: "QuickScreen Test".to_string(),
        codecs: vec!["h265".to_string(), "h264".to_string()],
        max_res: "3840x2160@60".to_string(),
        pin_required: false,
        busy: false,
        preemption_policy: PreemptionPolicy::LastWins,
        software_version: "0.1.0".to_string(),
        ip: Ipv4Addr::LOCALHOST,
        port: 9879,
    };

    let mut broadcaster = MdnsBroadcaster::new().expect("create mDNS broadcaster");
    broadcaster
        .register(&initial)
        .expect("register initial service");
    assert!(broadcaster
        .current_fullname()
        .unwrap()
        .starts_with(&initial.room_name));

    let browser = MdnsBrowser::new().expect("create mDNS browser");

    let wait_for_room = |target_room: &str| -> Option<TvServiceInfo> {
        let deadline = Instant::now() + Duration::from_secs(5);
        while Instant::now() < deadline {
            if let Some(DiscoveryEvent::Resolved(found)) =
                browser.recv_timeout(Duration::from_millis(200))
            {
                if found.device_id == unique_id && found.room_name == target_room {
                    return Some(found);
                }
            }
        }
        None
    };

    let found_initial = wait_for_room(&initial.room_name)
        .expect("browser should discover initial mDNS advertisement");
    assert_eq!(found_initial.port, 9879);
    assert_eq!(found_initial.org_name, "QuickScreen Test");

    // Dynamically rename room and re-register
    let renamed = format!("RoomBeta-{}", std::process::id());
    broadcaster
        .update_room_name(&renamed)
        .expect("dynamic room-name re-registration");
    assert!(broadcaster
        .current_fullname()
        .unwrap()
        .starts_with(&renamed));

    let found_renamed = wait_for_room(&renamed)
        .expect("browser should discover dynamically re-registered room name");
    assert_eq!(found_renamed.device_id, unique_id);
    assert_eq!(found_renamed.room_name, renamed);

    let _ = broadcaster.shutdown();
    let _ = browser.shutdown();
}
