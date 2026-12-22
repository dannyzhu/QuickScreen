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
