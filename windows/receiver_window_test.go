package main

import (
	"bytes"
	"github.com/egoist/mygo"
	"github.com/egoist/mygo/ui"
	"os"
	"path/filepath"
	"quickscreen/internal/app"
	"quickscreen/internal/receiver"
	"strings"
	"testing"
	"time"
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

func TestReceiverVideoClickAndSpace(t *testing.T) {
	for _, source := range []string{"AirPlay", "DLNA"} {
		t.Run(source, func(t *testing.T) {
			s := receiver.New(t.TempDir(), "test")
			defer s.Close()
			o := &outputWindow{seen: s.Status()}
			o.seen.Current = &receiver.Screen{Width: 1920, Height: 1080}
			o.seen.Enabled, o.seen.Video, o.seen.Source = true, true, source
			o.seen.Media.PictureReady = true
			o.seen.OnDemand = true
			var actions []string
			o.send = func(a string, _ map[string]any) { actions = append(actions, a) }
			tt := ui.NewTester(o.content(s), 960, 540)
			tt.Frame()
			tt.Key(0, ui.KeySpace)
			tt.KeyRepeat(0, ui.KeySpace)
			tt.ClickAt(480, 270)
			if len(actions) != 1 {
				t.Fatal("held space repeated or single click fired before double-click deadline", actions)
			}
			tt.Advance(time.Second)
			tt.Frame()
			tt.ClickAt(480, 270)
			tt.ClickAt(480, 270)
			tt.Advance(time.Second)
			tt.Frame()
			tt.Press(210, 130)
			tt.Move(240, 150)
			tt.Release(240, 150)
			tt.Advance(time.Second)
			tt.Frame()
			tt.ClickAt(480, 270)
			o.seen.PlaybackID++
			tt.Advance(time.Second)
			tt.Frame()
			tt.ClickAt(480, 270)
			o.seen.OnDemand = false
			tt.Frame()
			tt.Key(0, ui.KeySpace)
			tt.Advance(time.Second)
			tt.Frame()
			if got := strings.Join(actions, ","); got != "pause,pause,double" {
				t.Fatalf("actions %q", got)
			}
		})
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

func TestReceiverLoadingAcrossProtocols(t *testing.T) {
	for _, tc := range []struct {
		source   string
		onDemand bool
	}{{"Direct", false}, {"AirPlay", false}, {"AirPlay", true}, {"DLNA", true}} {
		v := receiver.State{Video: true, Source: tc.source, OnDemand: tc.onDemand}
		v.Media.Position = 15
		if !waitingForPicture(v) || showVideoHost(v) {
			t.Errorf("missing loading overlay for %s (on demand %v)", tc.source, tc.onDemand)
		}
		v.RemoteQR = "remote"
		if waitingForPicture(v) || showVideoHost(v) {
			t.Error("video covered QR")
		}
		v.RemoteQR = ""
		v.Media.Width = 1280
		v.Media.PictureReady = true
		if waitingForPicture(v) || !showVideoHost(v) {
			t.Error("first picture hidden")
		}
	}
	if waitingForPicture(receiver.State{Source: "AirPlay"}) {
		t.Error("audio only session waiting for video")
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
	v.Media.PictureReady = true
	tt.Frame()
	if len(tt.Texts()) != 0 {
		t.Fatal("native video still covered")
	}
}

func TestLoadingSurfaceUsesGrayGradientAndAnimatesOnlyBeforePicture(t *testing.T) {
	s := receiver.New(t.TempDir(), "test")
	defer s.Close()
	o := outputWindow{seen: s.Status()}
	v := &o.seen
	v.Enabled, v.Video, v.OnDemand, v.Source = true, true, true, "AirPlay"
	v.Current = &receiver.Screen{Width: 1920, Height: 1080}
	tt := ui.NewTester(o.content(s), 1280, 720)
	frame := tt.Image()
	corner, center := frame.RGBAAt(5, 5), frame.RGBAAt(500, 300)
	if corner.R < 200 || center.R <= corner.R || center.B < center.R {
		t.Fatalf("expected light gray gradient: %v %v", corner, center)
	}
	before := bytes.Clone(frame.Pix)
	tt.Advance(120 * time.Millisecond)
	if bytes.Equal(tt.Image().Pix, before) {
		t.Fatal("loading spinner did not advance")
	}
	v.LoadingScalePct = 120
	tt.Frame()
	if !strings.Contains(strings.Join(tt.Texts(), ""), "正在加载视频") {
		t.Fatal("missing scaled label")
	}
	v.Media.Width = 1920
	v.Media.PictureReady = true
	tt.Frame()
	tt.Advance(time.Second)
	if len(tt.Texts()) != 0 || tt.FramePending() {
		t.Fatal("animation still active over video")
	}
}

func TestReceiverFullscreenCursor(t *testing.T) {
	for _, source := range []string{"standby", "Direct", "AirPlay", "DLNA"} {
		t.Run(source, func(t *testing.T) {
			s := receiver.New(t.TempDir(), "test")
			defer s.Close()
			o := outputWindow{seen: s.Status(), send: func(string, map[string]any) {}}
			v := &o.seen
			v.Enabled, v.Presentation, v.Mode = true, "standby", "fullscreen"
			v.Current = &receiver.Screen{Width: 1920, Height: 1080}
			v.Wallpapers = nil
			if source != "standby" {
				v.Source, v.Video = source, true
				v.OnDemand = source != "Direct"
			}
			if source == "DLNA" {
				v.Media.Width = 1920
				v.Media.PictureReady = true
			}
			tt := ui.NewTester(o.content(s), 480, 270)
			check := func(want ui.Cursor) {
				t.Helper()
				if got := tt.Cursor(); got != want {
					t.Fatalf("cursor at %v: got %v want %v", tt.Now(), got, want)
				}
			}
			tt.Move(120, 100)
			tt.Advance(4 * time.Second)
			tt.Move(121, 100)
			tt.Advance(time.Second)
			check(ui.CursorDefault)
			// Receiving the first picture or another state update is not local input.
			v.Media.Width = 1920
			v.Media.PictureReady = true
			tt.Frame()
			tt.Advance(3999 * time.Millisecond)
			check(ui.CursorDefault)
			tt.Advance(time.Millisecond)
			check(ui.CursorNone)
			tt.Move(123, 100)
			check(ui.CursorDefault)
			tt.Advance(5 * time.Second)
			check(ui.CursorNone)
			tt.ClickAt(123, 100)
			check(ui.CursorDefault)
			tt.Advance(5 * time.Second)
			check(ui.CursorNone)
			tt.Move(-10, -10)
			tt.Advance(6 * time.Second)
			check(ui.CursorDefault)
			tt.Move(123, 100)
			check(ui.CursorDefault)
			tt.Advance(5 * time.Second)
			check(ui.CursorNone)
			o.menuOpen = true
			tt.Frame()
			tt.Advance(6 * time.Second)
			check(ui.CursorDefault)
			o.menuOpen = false
			tt.Frame()
			check(ui.CursorDefault)
			tt.Advance(5 * time.Second)
			check(ui.CursorNone)
			tt.SetWindowActive(false)
			tt.Advance(6 * time.Second)
			check(ui.CursorDefault)
			tt.SetWindowActive(true)
			tt.Advance(5 * time.Second)
			check(ui.CursorNone)
			for _, mode := range []string{"window", "pip"} {
				v.Mode = mode
				tt.Frame()
				tt.Advance(6 * time.Second)
				check(ui.CursorDefault)
				v.Mode = "fullscreen"
				tt.Frame()
				check(ui.CursorDefault)
				tt.Advance(5 * time.Second)
				check(ui.CursorNone)
			}
			v.Enabled = false
			tt.Frame()
			check(ui.CursorDefault)
		})
	}
}

func TestReceiverPower(t *testing.T) {
	var requests []bool
	power := receiverPower{apply: func(on bool) bool {
		requests = append(requests, on)
		return true
	}}
	v := receiver.State{Mode: "fullscreen", Current: &receiver.Screen{ID: "panel"}, Presentation: "standby"}
	check := func(want bool) {
		t.Helper()
		if power.held != want || power.blockScreenSaver(0xf140) != want {
			t.Fatalf("power = %+v, want awake %t", power, want)
		}
		for _, cmd := range []uintptr{0xf141, 0xf060, 0xf170} {
			if power.blockScreenSaver(cmd) {
				t.Fatalf("intercepted secure or unrelated command %x", cmd)
			}
		}
	}
	power.configure(v, true)
	check(false)
	v.Enabled = true
	power.configure(v, true)
	check(true)
	v.Presentation, v.Source = "silent", "AirPlay"
	power.configure(v, true)
	check(true)
	power.minimized = true
	power.sync()
	check(false)
	power.minimized, power.suspended = false, true
	power.sync()
	check(false)
	power.suspended = false
	power.sync()
	check(true)
	power.configure(v, false)
	check(false)
	for _, mode := range []string{"window", "pip"} {
		v.Mode, v.KeepScreenOn = mode, false
		power.configure(v, true)
		check(false)
		v.KeepScreenOn = true
		power.configure(v, true)
		check(true)
	}
	v.Mode, v.Source = "fullscreen", ""
	power.configure(v, true)
	check(false)
	v.Presentation = "standby"
	power.configure(v, true)
	check(true)
	power.release()
	power.release()
	check(false)
	if len(requests) != 10 {
		t.Fatalf("redundant or missing power transitions: %v", requests)
	}
}

func TestAirPlayHandoffShowsLoadingWithoutOldVideo(t *testing.T) {
	v := receiver.State{AirHandoff: true, Mode: "fullscreen", Enabled: true, Current: &receiver.Screen{}}
	if !v.Visible() || !waitingForPicture(v) || showVideoHost(v) {
		t.Fatal("handoff should show the empty loading surface")
	}
	v.AirHandoff = false
	if v.Visible() || waitingForPicture(v) {
		t.Fatal("disconnected silent receiver did not hide")
	}
}

func TestSubtitleBottomMenu(t *testing.T) {
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "settings.json"), []byte(`{"subtitleFont":"mono","subtitleSize":125}`), 0600); err != nil {
		t.Fatal(err)
	}
	s := receiver.New(dir, "test")
	defer s.Close()
	gap := func() []*mygo.MenuItem {
		v := s.Status()
		v.OnDemand = true
		items := outputMenu(v, func(action string, params map[string]any) {
			if action != "configure" || s.Configure(params) != nil {
				t.Fatal("subtitle action failed", action, params)
			}
		})
		for _, name := range []string{"字幕", "底部间距"} {
			var children []*mygo.MenuItem
			for _, item := range items {
				if item.Label == name {
					children = item.Submenu
				}
			}
			if len(children) == 0 {
				t.Fatal("missing menu", name)
			}
			items = children
		}
		return items
	}
	if gap()[0].Label != "当前 3 dp" || s.Status().SubtitleSize != 125 {
		t.Fatal("default gap")
	}
	click := func(label string) {
		for _, item := range gap() {
			if item.Label == label && !item.Disabled {
				item.Click(item, nil)
				return
			}
		}
		t.Fatal("missing action", label)
	}
	click("增加 1 dp")
	if gap()[0].Label != "当前 4 dp" {
		t.Fatal("step up")
	}
	for i := 0; i < 4; i++ {
		click("减少 1 dp")
	}
	if gap()[0].Label != "当前 0 dp" || !gap()[2].Disabled {
		t.Fatal("lower bound")
	}
	reopened := receiver.New(dir, "test")
	defer reopened.Close()
	if reopened.Status().SubtitleBottomDp != 0 {
		t.Fatal("zero gap was not saved")
	}
	click("恢复默认（3 dp）")
	if gap()[0].Label != "当前 3 dp" || s.Configure(map[string]any{"subtitleBottomDp": 101}) == nil {
		t.Fatal("invalid gap")
	}
}
