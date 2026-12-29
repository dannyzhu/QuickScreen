package receiver

import (
	"quickscreen/internal/airplay"
	"testing"
	"time"
)

func TestAirPlayDisplayModeHandoff(t *testing.T) {
	for _, mode := range []string{"fullscreen", "pip"} {
		t.Run(mode, func(t *testing.T) { checkAirPlayHandoff(t, mode) })
	}
}

func checkAirPlayHandoff(t *testing.T, mode string) {
	s := New(t.TempDir(), "test")
	defer s.Close()
	s.SetScreens([]Screen{{ID: "panel", Width: 1920, Height: 1080}}, "panel")
	if err := s.Start("127.0.0.1", 0); err != nil {
		t.Fatal(err)
	}
	s.SetMode(mode)
	// Inject the events immediately before and after an AirPlay sender switches streams.
	stream := func(url bool) {
		s.mu.Lock()
		defer s.mu.Unlock()
		if err := s.take(s.lan, "AirPlay"); err != nil {
			t.Fatal(err)
		}
		s.lan.url = url
		s.state.Video = true
		s.state.Media.PictureReady = true
	}
	end := func() {
		s.mu.Lock()
		defer s.mu.Unlock()
		s.airEvent(s.lan, airplay.Event{Kind: "end"})
	}
	for _, url := range []bool{false, true} {
		stream(url)
		end()
		v := s.Tick()
		if !v.AirHandoff || !v.Visible() || v.Mode != mode || v.Busy || v.Video || v.Media.PictureReady || v.Source != "" {
			t.Fatalf("AirPlay url=%v: preserve only the empty surface during handoff, visible=%v mode=%s", url, v.Visible(), v.Mode)
		}
	}
	time.Sleep(1500 * time.Millisecond)
	if s.Tick().Visible() {
		t.Fatal("silent standby left a window after disconnect")
	}
	stream(false)
	if s.Status().Mode != mode {
		t.Fatal("mirror lost display mode")
	}
	s.End()
	if s.Status().Visible() {
		t.Fatal("locally stopped window still visible")
	}
	stream(true)
	s.SetMode("window")
	end()
	if v := s.Tick(); v.Visible() || v.Mode != "window" {
		t.Fatal("remote stop overrode local exit")
	}
	if err := s.Configure(map[string]any{"presentation": "standby"}); err != nil {
		t.Fatal(err)
	}
	stream(false)
	s.SetMode(mode)
	for _, url := range []bool{true, false} {
		end()
		v := s.Tick()
		if !v.Visible() || v.AirHandoff || v.Video || v.Mode != mode {
			t.Fatal("expected immediate standby in selected mode")
		}
		stream(url)
		if s.Status().Mode != mode {
			t.Fatal("switching AirPlay streams changed display mode")
		}
	}
}

func TestMirrorRetryOnlyStepsDownAfterFailedStart(t *testing.T) {
	v := State{Settings: defaults(), Current: &Screen{ID: "main", Width: 5120, Height: 2880, Hz: 60}}
	v.AirPlayResolution = "5k"
	var r mirrorRetry
	if r.next(v) != "5120 2880 30" {
		t.Fatal("initial offer")
	}
	r.finish(1, false)
	if r.next(v) != "5120 2880 30" {
		t.Fatal("short connection")
	}
	r.finish(3, true)
	if r.next(v) != "5120 2880 30" {
		t.Fatal("working mirror")
	}
	r.finish(2, false)
	if r.next(v) != "3840 2160 60" {
		t.Fatal("first fallback")
	}
	r.finish(2, false)
	if r.next(v) != "1920 1080 60" {
		t.Fatal("compatibility fallback")
	}
	v.Current.ID = "other"
	if r.next(v) != "5120 2880 30" {
		t.Fatal("new monitor")
	}
}
