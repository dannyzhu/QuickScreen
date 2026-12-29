package receiver_test

import (
	"fmt"
	"io"
	"net"
	"net/http"
	"quickscreen/internal/receiver"
	"strings"
	"testing"
)

func TestDirectListenerAdvertisesOnlyPublicReceiverMetadata(t *testing.T) {
	s := receiver.New(t.TempDir(), "2.0-test")
	defer s.Close()
	s.SetScreens([]receiver.Screen{{ID: "monitor", Width: 5120, Height: 2160, LogicalWidth: 2560, LogicalHeight: 1080, Hz: 60}}, "monitor")
	if e := s.Configure(map[string]any{"pin": "3719", "wifiPassword": "secretNeverPublic", "name": "Office", "displayMode": "pip"}); e != nil {
		t.Fatal(e)
	}
	if e := s.Start("127.0.0.1", 0); e != nil {
		t.Fatal(e)
	}
	v := s.Status()
	if !v.DirectReady || v.AirReady || v.DLNAReady || !v.Enabled || v.Visible() {
		t.Fatal(v)
	}
	url := fmt.Sprintf("http://127.0.0.1:%d", v.WebPort)
	for _, p := range []string{"/api/v1/bootstrap", "/", "/api/v1/config", "/guide"} {
		r, e := http.Get(url + p)
		if e != nil {
			t.Fatal(e)
		}
		data, _ := io.ReadAll(r.Body)
		r.Body.Close()
		text := string(data)
		if strings.Contains(text, "secretNeverPublic") || strings.Contains(text, "3719") || strings.Contains(text, "monitor") {
			t.Fatal("private metadata on LAN")
		}
		if p == "/api/v1/bootstrap" && (!strings.Contains(text, "h265:5120x2160@60,h264:3840x2160@60") || !strings.Contains(text, "Office") || !strings.Contains(text, "IDLE")) {
			t.Fatal(text)
		}
		if p != "/api/v1/bootstrap" && p != "/guide" && r.StatusCode != 404 {
			t.Fatal(p, r.StatusCode)
		}
	}
	s.Close()
	s.Close()
	if s.Status().Enabled {
		t.Fatal("receiver still active")
	}
	for _, p := range []int{v.ControlPort, v.WebPort} {
		n, e := net.Listen("tcp4", fmt.Sprintf("127.0.0.1:%d", p))
		if e != nil {
			t.Fatal(e)
		}
		n.Close()
	}
}
func TestSendingPrivacyAndSuspendDoNotResurrectStoppedReceiver(t *testing.T) {
	s := receiver.New(t.TempDir(), "test")
	defer s.Close()
	s.SetScreens([]receiver.Screen{{ID: "panel", Width: 1920, Height: 1080, LogicalWidth: 1920, LogicalHeight: 1080, Hz: 60}}, "panel")
	s.Configure(map[string]any{"dynamicPin": true, "presentation": "standby"})
	if err := s.Start("127.0.0.1", 0); err != nil {
		t.Fatal(err)
	}
	v := s.Status()
	if !v.Visible() || len(v.TemporaryPIN) != 4 || v.Busy {
		t.Fatal(v)
	}
	s.SetSending(true)
	if !s.Status().Busy || s.Status().AirReady {
		t.Fatal("sending must reserve receiver")
	}
	s.Suspend()
	if s.Status().Visible() || s.Status().Enabled {
		t.Fatal("service leaked while suspended")
	}
	s.SetSending(false)
	if e := s.Resume(); e != nil || !s.Status().Enabled || s.Status().DeviceID != v.DeviceID {
		t.Fatal(e)
	}
	s.Suspend()
	s.Close()
	s.Resume()
	if s.Status().Enabled {
		t.Fatal("explicit stop lost while suspended")
	}
}

func TestStandbyHUDTracksRapidToggleAndDisplayMode(t *testing.T) {
	s := receiver.New(t.TempDir(), "test")
	defer s.Close()
	s.SetScreens([]receiver.Screen{{ID: "monitor", Width: 3456, Height: 1972, LogicalWidth: 1728, LogicalHeight: 986, Hz: 60}}, "monitor")
	if err := s.Start("127.0.0.1", 0); err != nil {
		t.Fatal(err)
	}
	for _, enabled := range []bool{true, false, true} {
		if err := s.Configure(map[string]any{"presentation": "standby", "debug": enabled}); err != nil {
			t.Fatal(err)
		}
		if (s.Tick().HUD != "") != enabled {
			t.Fatalf("stale HUD after debug=%v", enabled)
		}
	}
	s.SetMode("pip")
	text := s.Tick().HUD
	if !strings.Contains(text, "3456×1972@60Hz · 画中画") || !strings.Contains(text, "等待投屏") {
		t.Fatal(text)
	}
}

func TestDirectDisplayChoiceKeepsLargerScreenReachable(t *testing.T) {
	s := receiver.New(t.TempDir(), "test")
	defer s.Close()
	s.SetScreens([]receiver.Screen{{ID: "primary", Width: 1920, Height: 1080, Hz: 60}, {ID: "other", Width: 5120, Height: 2880, Hz: 60}}, "primary")
	if e := s.Configure(map[string]any{"allowDisplaySelection": true}); e != nil {
		t.Fatal(e)
	}
	if e := s.Start("127.0.0.1", 0); e != nil {
		t.Fatal(e)
	}
	r, e := http.Get(fmt.Sprintf("http://127.0.0.1:%d/api/v1/bootstrap", s.Status().WebPort))
	if e != nil {
		t.Fatal(e)
	}
	defer r.Body.Close()
	data, _ := io.ReadAll(r.Body)
	if !strings.Contains(string(data), "h265:5120x2880@60") || !strings.Contains(string(data), `"display_px":"1920x1080@60"`) {
		t.Fatal(string(data))
	}
}
