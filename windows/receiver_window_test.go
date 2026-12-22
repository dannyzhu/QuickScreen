package main

import (
	"github.com/egoist/mygo"
	"github.com/egoist/mygo/ui"
	"quickscreen/internal/app"
	"quickscreen/internal/receiver"
	"strings"
	"testing"
)

func TestReceiverRoutesPhysicalPixelsAndSeparatesWindowFrames(t *testing.T) {
	d := mygo.Display{Label: "DISPLAY1", ScaleFactor: 2, Bounds: mygo.Rectangle{Width: 2560, Height: 1440}, WorkArea: mygo.Rectangle{Width: 2560, Height: 1400}}
	v := monitorTarget(d)
	if len(v.ID) != 32 || v.Width != 5120 || v.LogicalHeight != 1440 {
		t.Fatal(v)
	}
	pip := outputBounds(d, "pip")
	win := outputBounds(d, "window")
	if pip.Width >= win.Width || win.Width >= d.WorkArea.Width || pip.X+pip.Width > d.WorkArea.Width {
		t.Fatal(pip, win)
	}
	s := receiver.State{Settings: receiver.Settings{Debug: true, AlwaysOnTop: true}, Source: "Direct", Mode: "fullscreen"}
	m := outputMenu(s, func(string, map[string]any) {})
	labels := map[string]bool{}
	for _, i := range m {
		labels[i.Label] = true
	}
	for _, l := range []string{"画中画", "窗口", "全屏", "显示调试信息", "始终置顶", "结束接收", "停止接收服务"} {
		if !labels[l] {
			t.Fatal(l)
		}
	}
}
func TestLocalReceiverHiddenFromItsOwnSendList(t *testing.T) {
	list := []app.DiscoveredDevice{{ID: "self"}, {ID: "other"}}
	v := app.Snapshot{Devices: list}
	shown := withoutSelf(v, "self")
	if len(shown.Devices) != 1 || shown.Devices[0].ID != "other" || list[0].ID != "self" {
		t.Fatal("must hide only own identity")
	}
}

func TestReceiverSurfaceDoubleClick(t *testing.T) {
	for _, mode := range []string{"window", "pip", "fullscreen"} {
		for _, source := range []string{"standby", "Direct"} {
			t.Run(mode+"/"+source, func(t *testing.T) {
				s := receiver.New(t.TempDir(), "test")
				defer s.Close()
				s.SetMode(mode)
				r := receiverController{commands: make(chan receiveRequest, 8)}
				o := &r.viewer
				o.send = r.send
				o.seen = s.Status()
				o.seen.Enabled = true
				o.seen.Presentation = "standby"
				o.seen.Current = &receiver.Screen{Width: 1920, Height: 1080}
				o.seen.Wallpapers = nil
				if source != "standby" {
					o.seen.Source, o.seen.Video = source, true
				}
				tt := ui.NewTester(o.content(s), 960, 540)
				tt.Frame()
				tt.ClickAt(480, 270)
				tt.Frame()
				if len(r.commands) != 0 {
					t.Fatal("single click changed mode")
				}
				tt.ClickAt(480, 270)
				tt.Frame()
				if len(r.commands) != 1 || (<-r.commands).action != "double" {
					t.Fatalf("double left click did not send exactly one fullscreen toggle from %s", mode)
				}
			})
		}
	}
}

func TestReceiverSurfaceConsecutiveDoubleClicks(t *testing.T) {
	s := receiver.New(t.TempDir(), "test")
	defer s.Close()
	o := &outputWindow{seen: s.Status()}
	o.seen.Enabled, o.seen.Video, o.seen.Source = true, true, "AirPlay"
	o.seen.Current = &receiver.Screen{Width: 1920, Height: 1080}
	count := 0
	o.send = func(a string, _ map[string]any) {
		if a == "double" {
			s.ToggleFullscreen()
			o.seen.Mode = s.Status().Mode
			count++
		}
	}
	tt := ui.NewTester(o.content(s), 400, 225)
	tt.Frame()
	tt.RightClickAt(20, 20)
	tt.RightClickAt(20, 20)
	tt.ClickAt(10, 10)
	for i, want := range []string{"window", "fullscreen", "fullscreen", "window"} {
		tt.ClickAt(200, 100)
		tt.Frame()
		if o.seen.Mode != want || count != (i+1)/2 {
			t.Fatalf("click %d: mode=%s toggles=%d, want %s", i+1, o.seen.Mode, count, want)
		}
	}
}

func TestReceiverAirPlayLoadingBeforeFirstPicture(t *testing.T) {
	s := receiver.New(t.TempDir(), "test")
	defer s.Close()
	o := outputWindow{seen: s.Status()}
	v := &o.seen
	v.Enabled, v.Video, v.OnDemand, v.Debug = true, true, true, true
	v.Source = "AirPlay"
	v.Current = &receiver.Screen{Width: 1920, Height: 1080}
	v.HUD = "QuickScreen 性能与链路调试\n投屏状态  AirPlay · 缓冲中"
	tt := ui.NewTester(o.content(s), 960, 540)
	before := strings.Join(tt.Texts(), " ")
	if !strings.Contains(before, "正在加载视频") || !strings.Contains(before, "缓冲中") || strings.Contains(before, "电脑快连码") {
		t.Fatalf("no private loading surface with diagnostics: %q", before)
	}
	v.Media.Width, v.Media.Height = 1920, 1080
	tt.Frame()
	if len(tt.Texts()) != 0 {
		t.Fatal("native video still covered")
	}
}
