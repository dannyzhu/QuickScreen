package receiver_test

import (
	"quickscreen/internal/receiver"
	"testing"
)

func TestReceiverSettingsArePersistentButNeverAutoStart(t *testing.T) {
	dir := t.TempDir()
	s := receiver.New(dir, "test")
	defer s.Close()
	v := s.Status()
	if v.Enabled || v.Presentation != "silent" || v.DisplayMode != "window" || v.Template != "minimal" || v.CardTheme != "dark" || v.QRSizeDp != 30 || !v.AirPlay || !v.DLNA {
		t.Fatal("unsafe or inconsistent Mac defaults")
	}
	if err := s.Configure(map[string]any{"presentation": "standby", "displayMode": "pip", "debug": true, "alwaysOnTop": true, "pin": "1234"}); err != nil {
		t.Fatal(err)
	}
	if err := s.Configure(map[string]any{"displayMode": "bad", "pin": "bad", "volume": 101}); err == nil {
		t.Fatal("invalid changes must be atomic")
	}
	s.Close()
	other := receiver.New(dir, "test")
	defer other.Close()
	r := other.Status()
	if r.Enabled || r.Presentation != "standby" || r.DisplayMode != "pip" || !r.Debug || !r.AlwaysOnTop || !r.RequiresPin || r.Volume != 100 {
		t.Fatal("restore preferences without enabling service")
	}
}

func TestLoadingScale(t *testing.T) {
	dir := t.TempDir()
	s := receiver.New(dir, "test")
	defer s.Close()
	if s.Status().LoadingScalePct != 50 {
		t.Fatal("wrong default")
	}
	for _, pct := range []int{40, 120, 63, 39, 121} {
		err := s.Configure(map[string]any{"loadingScalePct": pct})
		if (err == nil) != (pct >= 40 && pct <= 120) {
			t.Fatalf("scale %d: %v", pct, err)
		}
	}
	s.Close()
	again := receiver.New(dir, "test")
	defer again.Close()
	if again.Status().LoadingScalePct != 63 {
		t.Fatal("custom scale lost")
	}
}

func TestMirrorSettingsUsePhysicalScreenAndApplyAfterReload(t *testing.T) {
	dir := t.TempDir()
	s := receiver.New(dir, "test")
	defer s.Close()
	screens := []receiver.Screen{{ID: "a", Width: 5120, Height: 2880, Hz: 60, LogicalWidth: 2560, LogicalHeight: 1440}}
	s.SetScreens(screens, "a")
	if got := s.Status().MirrorMode(); got != "3840 2160 60" {
		t.Fatal(got)
	}
	if err := s.Configure(map[string]any{"airPlayResolution": "5k", "airPlayFPS": "auto"}); err != nil {
		t.Fatal(err)
	}
	if got := s.Status().MirrorMode(); got != "5120 2880 30" {
		t.Fatal(got)
	}
	if err := s.Configure(map[string]any{"airPlayFPS": "60"}); err != nil {
		t.Fatal(err)
	}
	if err := s.Configure(map[string]any{"airPlayFPS": "90"}); err == nil {
		t.Fatal("accepted 90")
	}
	again := receiver.New(dir, "test")
	defer again.Close()
	again.SetScreens(screens, "a")
	if got := again.Status().MirrorMode(); got != "5120 2880 60" {
		t.Fatal(got)
	}
	screens[0].Width, screens[0].Height, screens[0].Hz = 1440, 5120, 30
	again.SetScreens(screens, "a")
	if got := again.Status().MirrorMode(); got != "1440 5120 30" {
		t.Fatal(got)
	}
}
