package receiver_test

import (
	"github.com/ebitengine/purego"
	"path/filepath"
	"quickscreen/internal/receiver"
	"runtime"
	"testing"
	"time"
)

func TestRealDirectSessionReturnsToConfiguredStandby(t *testing.T) {
	s := receiver.New(t.TempDir(), "test")
	defer s.Close()
	s.SetScreens([]receiver.Screen{{ID: "panel", Width: 1920, Height: 1080, LogicalWidth: 1920, LogicalHeight: 1080, Hz: 60}}, "panel")
	s.Configure(map[string]any{"presentation": "standby", "pin": "7341"})
	if e := s.Start("127.0.0.1", 0); e != nil {
		t.Fatal(e)
	}
	s.ToggleFullscreen()
	_, file, _, _ := runtime.Caller(0)
	mod, e := purego.Dlopen(filepath.Join(filepath.Dir(file), "../../.mygo/native/darwin-"+runtime.GOARCH+"/libQsengine.dylib"), purego.RTLD_NOW|purego.RTLD_LOCAL)
	if e != nil {
		t.Fatal(e)
	}
	defer purego.Dlclose(mod)
	var connect func(string, uint16, string, *byte, uint8, *uint32) uintptr
	var stop func(uintptr)
	purego.RegisterLibFunc(&connect, mod, "qs_sender_connect")
	purego.RegisterLibFunc(&stop, mod, "qs_sender_disconnect")
	var mode uint32
	pin := []byte("7341\x00")
	h := connect("127.0.0.1", uint16(s.Status().ControlPort), "Synthetic", &pin[0], 0, &mode)
	if h == 0 {
		t.Fatal("no connection")
	}
	wait := func(source string) {
		t.Helper()
		for i := 0; i < 100; i++ {
			if s.Status().Source == source {
				return
			}
			time.Sleep(20 * time.Millisecond)
		}
		t.Fatalf("got %q expected %q", s.Status().Source, source)
	}
	defer stop(h)
	wait("Direct")
	if !s.Status().Busy || s.Status().Mode != "fullscreen" {
		t.Fatal("lost fullscreen")
	}
	if err := s.Configure(map[string]any{"debug": true}); err != nil {
		t.Fatal(err)
	}
	if s.Status().Source != "Direct" {
		t.Fatal("display change ended authenticated session")
	}
	s.Configure(map[string]any{"outputScreen": "ffffffffffffffffffffffffffffffff"})
	wait("")
	if s.Status().Visible() {
		t.Fatal("output disappeared but frame still visible")
	}
	s.Configure(map[string]any{"outputScreen": "auto"})
	if !s.Status().Visible() || s.Status().Mode != "fullscreen" {
		t.Fatal("lost manual fullscreen on return")
	}
	// Reverse the default and verify that a local exit also survives a remote stop.
	if err := s.Configure(map[string]any{"displayMode": "fullscreen"}); err != nil {
		t.Fatal(err)
	}
	h2 := connect("127.0.0.1", uint16(s.Status().ControlPort), "Next", &pin[0], 0, &mode)
	if h2 == 0 {
		t.Fatal("second connection")
	}
	wait("Direct")
	s.ToggleFullscreen()
	if s.Status().Mode != "window" {
		t.Fatal("local exit failed")
	}
	stop(h2)
	wait("")
	if got := s.Status().Mode; got != "window" {
		t.Fatalf("sender stop changed local window choice to %s", got)
	}
	s.SetMode("pip")
	h3 := connect("127.0.0.1", uint16(s.Status().ControlPort), "PiP", &pin[0], 0, &mode)
	if h3 == 0 {
		t.Fatal("PiP connection")
	}
	wait("Direct")
	stop(h3)
	wait("")
	if v := s.Status(); !v.Visible() || v.Mode != "pip" {
		t.Fatalf("lost PiP on standby: %s", v.Mode)
	}
}
