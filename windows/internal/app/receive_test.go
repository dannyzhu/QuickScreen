package app

import (
	"github.com/egoist/mygo/ui"
	"quickscreen/internal/receiver"
	"testing"
)

func TestReceiveTabAndTrayShareControls(t *testing.T) {
	s := receiver.New(t.TempDir(), "test")
	defer s.Close()
	a := New(Snapshot{}, nil, &fakeHost{})
	var actions []string
	a.Receive = s.Status()
	a.OnReceive = func(action string, changes map[string]any) {
		actions = append(actions, action)
		if action == "configure" {
			if err := s.Configure(changes); err != nil {
				t.Fatal(err)
			}
			a.Receive = s.Status()
		}
	}
	tt := ui.NewTesterWith(a.View, 820, 680, ui.TesterOptions{})
	tt.Frame()
	if err := tt.Click("接收"); err != nil {
		t.Fatal(err, tt.Texts())
	}
	tt.Frame()
	if len(actions) != 0 || !tt.HasText("允许接收投屏") {
		t.Fatal("navigating must not start the receiver", tt.Texts())
	}
	for _, key := range []string{"画中画", "始终置顶", "显示待机画面", "显示调试信息", "允许接收投屏"} {
		if e := tt.Click(key); e != nil {
			t.Fatal(key, e, tt.Texts())
		}
		tt.Frame()
	}
	if a.Receive.DisplayMode != "pip" || !a.Receive.AlwaysOnTop || a.Receive.Presentation != "standby" || !a.Receive.Debug || actions[len(actions)-1] != "start" {
		t.Fatal(actions)
	}
	tr := ui.NewTesterWith(func(c *ui.Context) { a.TrayView(c, func() {}, func() {}, func() {}) }, 336, 920, ui.TesterOptions{})
	tr.Frame()
	if e := tr.Click("接收投屏"); e != nil {
		t.Fatal(e, tr.Texts())
	}
	tr.Frame()
	if e := tr.Click("窗口"); e != nil || a.Receive.DisplayMode != "window" {
		t.Fatal(e, tr.Texts())
	}
	// A playback menu override must not leave the saved mode highlighted.
	s.SetMode("pip")
	a.Receive = s.Status()
	tr.Frame()
	if e := tr.Click("窗口"); e != nil || a.Receive.Mode != "window" {
		t.Fatal("cannot return to saved window mode from tray", e, a.Receive.Mode)
	}
	s.SetMode("pip")
	a.Receive = s.Status()
	tt.Frame()
	if e := tt.Click("窗口"); e != nil || a.Receive.Mode != "window" {
		t.Fatal("cannot return to saved window mode from receive tab", e, a.Receive.Mode)
	}
}
