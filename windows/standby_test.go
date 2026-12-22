package main

import (
	"bytes"
	"image"
	"image/color"
	"image/png"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/egoist/mygo/ui"
	"quickscreen/internal/receiver"
)

func TestStandbyPublicInformation(t *testing.T) {
	state := receiver.New(t.TempDir(), "1.2.3").Status()
	state.Enabled = true
	state.Template = "meeting"
	state.Host = "192.168.1.1"
	state.Code = "000-40G"
	state.GuideURL = "http://192.168.1.1:9980/guide"
	state.Pin = "4321"
	state.WifiPassword = "DO_NOT_DISPLAY"
	state.TemporaryPIN = "5555"
	state.Current = &receiver.Screen{Width: 3840, Height: 2160, Hz: 60}
	state.Debug = true
	v := new(standbyView)
	tt := ui.NewTester(func(c *ui.Context) { v.render(c, state, nil, "FPS 60\nUDP") }, 960, 540)
	texts := strings.Join(tt.Texts(), " ")
	for _, want := range []string{"QuickScreen Windows", "5555", "000-40G", "3840×2160", "投屏到", "扫码", "FPS 60", "UDP"} {
		if !strings.Contains(texts, want) {
			t.Errorf("missing %s in %s", want, texts)
		}
	}
	state.ShowQuickCode = false
	state.TemporaryPIN = ""
	state.GuideURL += "#secret"
	state.Debug = false
	state.StandbyGuide = false
	tt.Frame()
	texts = strings.Join(tt.Texts(), " ")
	for _, secret := range []string{"000-40G", "192.168.1.1", "5555", "DO_NOT_DISPLAY", "4321", "FPS 60", "投屏到", "扫码"} {
		if strings.Contains(texts, secret) {
			t.Errorf("unexpected %s", secret)
		}
	}
}

func TestStandbyWallpaperLayoutAndCaching(t *testing.T) {
	state := receiver.New(t.TempDir(), "1").Status()
	state.Enabled = true
	state.WallpaperMotion = "none"
	state.WallpaperInterval = 0
	img := image.NewRGBA(image.Rect(0, 0, 1, 1))
	img.Set(0, 0, color.RGBA{R: 255, A: 255})
	var enc bytes.Buffer
	if err := png.Encode(&enc, img); err != nil {
		t.Fatal(err)
	}
	var count atomic.Int32
	load := func(id string) []byte {
		if id != "alpine.jpg" {
			return nil
		}
		count.Add(1)
		return enc.Bytes()
	}
	loaded := make(chan struct{}, 4)
	v := standbyView{invalidate: func() { loaded <- struct{}{} }}
	tt := ui.NewTester(func(c *ui.Context) { v.render(c, state, load, "") }, 960, 540)
	select {
	case <-loaded:
	case <-time.After(time.Second):
		t.Fatal("no async wallpaper")
	}
	for _, name := range []string{"minimal", "classic", "meeting"} {
		state.Template = name
		tt.Frame()
		inner := tt.Image().RGBAAt(200, 200)
		outer := tt.Image().RGBAAt(10, 10)
		if (inner.R > 170) != (name != "meeting") || (outer.R > 170) != (name == "minimal") {
			t.Errorf("%s inner=%v outer=%v", name, inner, outer)
		}
	}
	if count.Load() != 1 {
		t.Fatalf("loaded %d times", count.Load())
	}
}

func TestStandbyLateWallpaperCrossfade(t *testing.T) {
	state := receiver.New(t.TempDir(), "1").Status()
	state.Wallpapers = []string{"red", "blue"}
	state.WallpaperMotion = "none"
	state.WallpaperInterval = 5
	loaded := make(chan struct{}, 6)
	gate := make(chan struct{})
	v := standbyView{invalidate: func() { loaded <- struct{}{} }}
	load := func(id string) []byte {
		ink := color.RGBA{R: 255, A: 255}
		if id == "blue" {
			<-gate
			ink = color.RGBA{B: 255, A: 255}
		}
		img := image.NewRGBA(image.Rect(0, 0, 8, 8))

		var enc bytes.Buffer
		for y := range 8 {
			for x := range 8 {
				img.SetRGBA(x, y, ink)
			}
		}
		png.Encode(&enc, img)
		return enc.Bytes()
	}
	tt := ui.NewTester(func(c *ui.Context) { v.render(c, state, load, "") }, 480, 270)
	wait := func() {
		select {
		case <-loaded:
		case <-time.After(time.Second):
			t.Fatal("load stalled")
		}
		tt.Frame()
	}
	wait()
	tt.Advance(6 * time.Second)
	if tt.Image().RGBAAt(30, 70).R < 180 {
		t.Fatal("old image hidden before ready")
	}
	close(gate)
	wait()
	tt.Advance(600 * time.Millisecond)
	mid := tt.Image().RGBAAt(30, 70)
	if mid.R < 90 || mid.B < 90 {
		t.Fatalf("missing blend %v", mid)
	}
	tt.Advance(time.Second)
	if tt.Image().RGBAAt(30, 70).B < 180 {
		t.Fatal("new image did not settle")
	}
}

func TestStandbyRemoteAndExtremeLayout(t *testing.T) {
	state := receiver.New(t.TempDir(), "1").Status()
	state.Template = "meeting"
	state.ShowQuickCode = false
	state.RemoteQR = "http://192.168.1.1:9980/remote#private"
	state.CardTheme = "light"
	state.InfoAlign = "center"
	state.QRSizeDp = 180
	state.PanelWidthPct = 58
	state.PanelMarginTopDp = 96
	state.PanelMarginBottomDp = 96
	state.TitleFontSizeSp = 64
	state.DateFontSizeSp = 32
	state.TimeFontSizeSp = 96
	state.RoomFontSizeSp = 48
	state.Clock24h = false
	state.TemporaryPIN = "3333"
	state.CustomBroadcastName = "接收屏幕"
	v := standbyView{}
	tt := ui.NewTester(func(c *ui.Context) { v.render(c, state, nil, "") }, 960, 540)
	texts := strings.Join(tt.Texts(), " ")
	if strings.Contains(texts, "private") || !strings.Contains(texts, "接收屏幕") || !strings.Contains(texts, "3333") || !strings.Contains(texts, "手机遥控") {
		t.Fatal(texts)
	}
	state.RemoteQR = ""
	state.StandbyClock = false
	state.StandbyDate = false
	state.HideStandbyQr = true
	tt.Frame()
	if strings.Contains(strings.Join(tt.Texts(), " "), "手机遥控") || v.qr != nil {
		t.Fatal("expired remote QR retained")
	}
}

func TestStandbyHUDMatchesMacPanel(t *testing.T) {
	text := "QuickScreen 性能与链路调试\n目标屏幕  3456×1972@60 · 窗口\n系统版本  Windows 11 · arm64\n网络与IP  192.0.2.1\n投屏状态  等待投屏"
	tt := ui.NewTester(func(c *ui.Context) {
		ui.Box(c).Size(960, 540).Background(ui.Hex("#ffffff")).Children(func() {
			standbyCanvas{w: 960, h: 540, scale: 1}.debug(c, text)
		})
	}, 960, 540)
	img := tt.Image()
	if img.RGBAAt(390, 37).R > 90 || img.RGBAAt(400, 37).R < 230 {
		t.Error("expected Mac 544pt panel at 70% scale with 16pt inset")
	}
	if px := img.RGBAAt(22, 23); px.B <= px.R || px.R < 120 {
		t.Errorf("expected idle indicator, got %v", px)
	}
	texts := strings.Join(tt.Texts(), "|")
	if !strings.Contains(texts, "投屏状态:|等待投屏") || !strings.Contains(texts, "网络与IP:|192.0.2.1") {
		t.Fatal(texts)
	}
}
