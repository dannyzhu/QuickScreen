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
