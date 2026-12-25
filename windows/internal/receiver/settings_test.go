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
