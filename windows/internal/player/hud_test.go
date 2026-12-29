package player

import (
	"net/url"
	"strings"
	"testing"
	"time"
)

func TestHUDOnlyPrintsCurrentNumericEndpointsAndNoIdentity(t *testing.T) {
	var h HUD
	stats := map[string]any{"transport": "udp", "audio_transport": "tls", "audio_codec": "opus", "audio_sample_rate": float64(24000), "audio_sender": "192.168.1.1:5054", "video_sender": "192.168.1.1:5055", "video_receiver": "192.168.1.2:5056", "video_quality": "hd", "video_bitrate_mode": "abr", "audio_receiver": "secret:5057", "client_name": "secret", "session_id": "secret", "client_id": "secret", "selected_codec": "h265", "encoder": "hardware"}
	s := h.Text(Status{}, "Direct", "192.168.1.2", "4K", stats)
	for _, key := range []string{"UDP", "TCP/TLS", "Opus", "24 kHz", "192.168.1.1:5054", "192.168.1.1:5055", "192.168.1.2:5056", "高清", "ABR", "硬编", "H.265"} {
		if !strings.Contains(s, key) {
			t.Error(key, s)
		}
	}
	if strings.Contains(s, "secret") {
		t.Fatal(s)
	}
	idle := h.Text(Status{Details: "secret"}, "", "192.168.1.2", "4K", stats)
	if strings.Contains(idle, "secret") || strings.Contains(idle, "192.168.1.1") || !strings.Contains(idle, "等待投屏") {
		t.Fatal(idle)
	}
}

// Capture the commands handed to libmpv without depending on a GPU.
type overlaySink struct {
	engine
	args []string
}

func (e *overlaySink) command(args ...string) error { e.args = args; return nil }
func (e *overlaySink) set(key, value string) error  { return nil }
func (e *overlaySink) get(key string) string {
	return map[string]string{"osd-width": "1920", "osd-height": "1080"}[key]
}

func TestPauseShowsCenteredPlayAboveVideoIndependentOfDebug(t *testing.T) {
	out := &overlaySink{}
	p := &Player{backend: out, relay: &Relay{}, pictureReady: true}
	if err := p.Pause(true); err != nil {
		t.Fatal(err)
	}
	a := out.args
	if len(a) < 6 || a[0] != "osd-overlay" || a[1] == "1" || a[2] != "ass-events" ||
		!strings.Contains(a[3], `\pos(960,540)`) || !strings.Contains(a[3], `\p1`) {
		t.Fatalf("missing centered play indicator: %q", a)
	}
	if err := p.OSD(""); err != nil || out.args[1] == a[1] {
		t.Fatal("debug cleared play indicator")
	}
	if err := p.Pause(false); err != nil || out.args[1] != a[1] || out.args[2] != "none" {
		t.Fatal("indicator retained after resume")
	}
}

func TestHUDPlaybackUsesStyledRemovableOverlay(t *testing.T) {
	out := &overlaySink{}
	p := &Player{backend: out}
	if err := p.OSD("QuickScreen 性能与链路调试\n网络与IP  192.0.2.1\n投屏状态  Direct · 播放中\n质量延迟  优秀\n视频  {\\pos(0,0)}\\N"); err != nil {
		t.Fatal(err)
	}
	a := out.args
	if len(a) < 6 || a[0] != "osd-overlay" || a[2] != "ass-events" || a[4] != "0" || a[5] != "771" {
		t.Fatalf("expected scaled overlay, received %q", a[0])
	}
	for _, fragment := range []string{"\\p1", "\\bord0", "Consolas", "投屏状态:", "Direct · 播放中", "B8A394", "ABF087", "80DE4A", "000000", "\\1a&H40&"} {
		if !strings.Contains(a[3], fragment) {
			t.Errorf("missing %s", fragment)
		}
	}
	if strings.Contains(a[3], "{\\pos(0,0)}") || strings.Contains(a[3], "\\N") {
		t.Fatal("unsafe ASS markup")
	}
	if err := p.OSD(""); err != nil || len(out.args) < 3 || out.args[1] != a[1] || out.args[2] != "none" {
		t.Fatal("stale overlay", err)
	}
}

func TestHUDQualityMatchesMacAndDoesNotInventIdleMeasurements(t *testing.T) {
	for _, tt := range []struct {
		rtt, jitter float64
		want        string
	}{
		{6, 1, "优秀"}, {16, 6, "良好"}, {40, 15, "一般"}, {90, 30, "较差"},
	} {
		h := new(HUD)
		text := h.Text(Status{}, "Direct", "192.0.2.1", "4K", map[string]any{"rtt_ms": tt.rtt, "rtt_jitter_ms": tt.jitter})
		if !strings.Contains(text, "质量 "+tt.want) {
			t.Errorf("expected %s for %.0f, %.0f", tt.want, tt.rtt, tt.jitter)
		}
	}
	var h HUD
	s := h.Text(Status{}, "Direct", "192.0.2.1", "4K", map[string]any{})
	if !strings.Contains(s, "质量 —") {
		t.Error("unknown measurements should show a neutral badge")
	}
}

func TestAirPlayOpeningReportsBufferingUntilReady(t *testing.T) {
	u, _ := url.Parse("http://localhost:5989/master.m3u8")
	r, err := NewRelay(u, true)
	if err != nil {
		t.Fatal(err)
	}
	defer r.Close()
	p := &Player{backend: &overlaySink{}, relay: r, started: time.Now(), rate: 1}
	s := p.Status()
	if !s.Buffering || s.Ended || strings.Contains(s.Details, "0×0") || !strings.Contains(s.Details, "播放清单") {
		t.Fatalf("incorrect AirPlay opening state: %+v", s)
	}
}

type openingSink struct {
	overlaySink
	values map[string]string
}

func (e *openingSink) get(name string) string { return e.values[name] }

func (e *openingSink) set(name, value string) error {
	e.values[name] = value
	return nil
}

func TestPictureReadyRequiresVideoOutputAndStaysReadyUntilStop(t *testing.T) {
	be := &openingSink{values: map[string]string{"width": "1920", "time-pos": "0"}}
	p := &Player{backend: be, started: time.Now()}
	if p.Status().PictureReady {
		t.Fatal("dimensions alone exposed a blank host")
	}
	be.values["vo-configured"] = "yes"
	if !p.Status().PictureReady {
		t.Fatal("first picture at time zero still covered")
	}
	be.values = map[string]string{}
	if !p.Status().PictureReady {
		t.Fatal("temporary reconfiguration covered the last picture")
	}
	p.Stop()
	p.started = time.Now()
	if p.Status().PictureReady {
		t.Fatal("new stream inherited the old picture")
	}
}

func TestAirPlayLoadingFailureIsNotNormalEnd(t *testing.T) {
	for _, played := range []bool{false, true} {
		u, _ := url.Parse("http://localhost:5989/master.m3u8")
		r, err := NewRelay(u, true)
		if err != nil {
			t.Fatal(err)
		}
		defer r.Close()
		be := &openingSink{values: map[string]string{"idle-active": "no"}}
		p := &Player{backend: be, relay: r, started: time.Now(), rate: 1}
		if played {
			be.values["width"] = "1920"
			be.values["time-pos"] = "1.5"
		}
		p.Status()
		be.values = map[string]string{"idle-active": "yes"}
		status := p.Status()
		if !status.Ended || status.StartFailed == played {
			t.Fatalf("played=%t status=%+v", played, status)
		}
	}
}

type captionSink struct {
	overlaySink
	values map[string]string
}

func (c *captionSink) get(key string) string       { return c.values[key] }
func (c *captionSink) set(key, value string) error { c.values[key] = value; return nil }

func TestSubtitlePositionUsesOutputSizeAndDPI(t *testing.T) {
	out := &captionSink{values: map[string]string{"osd-height": "1200", "display-hidpi-scale": "2", "sid": "1"}}
	p := &Player{backend: out, started: time.Now(), relay: &Relay{}}
	if err := p.SubtitleStyle("sans", 125, "outline", 3); err != nil {
		t.Fatal(err)
	}
	if out.get("sub-margin-y") != "0" || number(out.get("sub-pos")) != 99.5 {
		t.Fatal(out.values)
	}
	out.values["osd-height"] = "600"
	p.Status()
	if number(out.get("sub-pos")) != 99 {
		t.Fatal(out.values)
	}
	out.values["display-hidpi-scale"] = "1.5"
	p.Status()
	if number(out.get("sub-pos")) != 99.25 {
		t.Fatal(out.values)
	}
	if err := p.SubtitleStyle("sans", 125, "outline", 0); err != nil || number(out.get("sub-pos")) != 100 {
		t.Fatal(err, out.values)
	}
}
