package receiver_test

import (
	"quickscreen/internal/receiver"
	"testing"
)

func TestPresentationUsesMonitorPixelsAndManualFullscreenSurvivesCast(t *testing.T) {
	s := receiver.New(t.TempDir(), "test")
	defer s.Close()
	screens := []receiver.Screen{{ID: "11111111111111111111111111111111", Width: 5120, Height: 2880, LogicalWidth: 2560, LogicalHeight: 1440, Hz: 60}, {ID: "22222222222222222222222222222222", Width: 2160, Height: 3840, LogicalWidth: 1440, LogicalHeight: 2560, Hz: 60}}
	s.SetScreens(screens, screens[1].ID)
	if e := s.Configure(map[string]any{"presentation": "standby", "displayMode": "pip"}); e != nil {
		t.Fatal(e)
	}
	r := s.Status()
	if r.Current == nil || r.Current.Width != 2160 || r.Mode != "pip" || len(r.DisplayState().Choices) > 0 {
		t.Fatal(r)
	}
	s.ToggleFullscreen()
	if s.Status().Mode != "fullscreen" {
		t.Fatal("PiP should enter fullscreen")
	}
	s.ToggleFullscreen()
	if s.Status().Mode != "window" {
		t.Fatal("double click from full screen should switch to window")
	}
	s.Configure(map[string]any{"displayMode": "window", "outputScreen": screens[1].ID, "allowDisplaySelection": true})
	if len(s.Status().DisplayState().Choices) != 2 {
		t.Fatal("screen choices unavailable")
	}
	s.SetScreens(screens[:1], "")
	if s.Status().Current != nil {
		t.Fatal("pinned display loss revealed content on primary")
	}
	s.SetScreens(screens, "")
	if s.Status().Current == nil {
		t.Fatal("display not restored")
	}
	s.Dismiss()
	if s.Status().Presentation != "silent" {
		t.Fatal("close did not sync standby preference")
	}
}
func TestReceiverPlaybackControlsRequireActiveSession(t *testing.T) {
	s := receiver.New(t.TempDir(), "test")
	defer s.Close()
	if s.Remote() == nil || s.Playback("rate", "1.5") == nil {
		t.Fatal("idle control accepted")
	}
	if err := s.Configure(map[string]any{"subtitleSize": 125, "subtitleEffect": "outline", "subtitleFont": "mono"}); err != nil {
		t.Fatal(err)
	}
	if s.Configure(map[string]any{"subtitleSize": 0}) == nil {
		t.Fatal("invalid subtitle size")
	}
	if s.Tick().SubtitleSize != 125 {
		t.Fatal("lost subtitle options")
	}
}
