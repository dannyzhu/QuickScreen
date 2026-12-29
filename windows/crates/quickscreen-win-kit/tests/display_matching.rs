use quickscreen_win_kit::*;

#[test]
fn physical_screen_caps_and_orientation_are_independent_from_window_size() {
    for (px, expected) in [
        ("5120x2880@120", (3840, 2160, 60)),
        ("3456x2234@120", (3342, 2160, 60)),
        ("5120x1440@60", (3840, 1080, 60)),
        ("2160x3840@60", (2160, 3840, 60)),
        ("2560x1600@50", (2560, 1600, 50)),
    ] {
        let metadata: BootstrapProbeMetadata =
            serde_json::from_value(serde_json::json!({"max_res":"3840x2160@60","display_px":px}))
                .unwrap();
        let device = metadata.resolve_probed_device(&ResolvedEndpoint {
            host: "192.0.2.4".to_owned(),
            port: 9870,
            source: EndpointSource::DirectAddress,
        });
        let preset = device
            .matched_display(DisplayOptions::default(), None)
            .unwrap();
        assert_eq!(
            (
                preset.pixel_width(),
                preset.pixel_height(),
                preset.refresh_rate_hz()
            ),
            expected,
            "{px}"
        );
    }
    let legacy = DiscoveredDevice::new("a", "b", "localhost");
    assert!(legacy
        .matched_display(DisplayOptions::default(), None)
        .is_none());
}

#[test]
fn odd_physical_or_decoder_bounds_never_round_up_above_the_panel() {
    let mut d = DiscoveredDevice::new("odd", "panel", "localhost");
    d.display_px = Some("1921x1081@60".into());
    let p = d.matched_display(DisplayOptions::default(), None).unwrap();
    assert_eq!((p.pixel_width(), p.pixel_height()), (1920, 1080));
    d.max_resolution = "1921x1081@60".into();
    d.display_px = Some("3840x2160@60".into());
    let p = d.matched_display(DisplayOptions::default(), None).unwrap();
    assert_eq!((p.pixel_width(), p.pixel_height()), (1920, 1080));
}

#[test]
fn automatic_uses_native_pixels_until_the_codec_or_transport_limit() {
    let mut d = DiscoveredDevice::new("native", "panel", "localhost");
    d.max_resolution = "8192x4320@60".into();
    for (px, expected) in [
        ("5120x2880@60", (5120, 2880)),
        ("3384x6016@60", (3384, 6016)),
        ("5120x1440@120", (5120, 1440)),
        ("16384x8640@60", (8192, 4320)),
    ] {
        d.display_px = Some(px.into());
        let p = d.matched_display(DisplayOptions::default(), None).unwrap();
        assert_eq!((p.pixel_width(), p.pixel_height()), expected);
        let low = d
            .matched_display(
                DisplayOptions {
                    tier: 1080,
                    ..Default::default()
                },
                None,
            )
            .unwrap();
        assert!(low.pixel_width().max(low.pixel_height()) <= 3840);
        assert!(low.pixel_width().min(low.pixel_height()) <= 1080);
    }
}

#[test]
fn mirror_native_choice_is_explicit_and_requires_a_reported_output() {
    let mut d = DiscoveredDevice::new("native", "5K", "localhost");
    assert!(!MirrorResolutionPreset::supported_presets(Some(&d))
        .contains(&MirrorResolutionPreset::Native));
    d.display_px = Some("5120x2880@60".into());
    d.max_resolution = "5120x2880@60".into();
    assert!(MirrorResolutionPreset::supported_presets(Some(&d))
        .contains(&MirrorResolutionPreset::Native));
}

#[test]
fn native_screen_label_uses_actual_display_not_decoder_ceiling() {
    let mut d = DiscoveredDevice::new("native", "5K", "localhost");
    d.display_px = Some("5120x2880@60".into());
    d.max_resolution = "5120x2880@60".into();
    d.codec_caps = "h265:8192x4320@60,h264:3840x2160@60".into();
    d.supported_codecs = vec![VideoCodec::H265, VideoCodec::H264];
    let view = serde_json::to_value(&d).unwrap();
    assert_eq!(view["resolutionSpec"]["width"], 5120);
    assert_eq!(view["resolutionSpec"]["tierBadge"], "5K");
}

#[test]
fn native_selection_before_connection_survives_until_capabilities_arrive() {
    assert_eq!(
        MirrorResolutionPreset::Native.clamped(None),
        MirrorResolutionPreset::Native
    );
}
