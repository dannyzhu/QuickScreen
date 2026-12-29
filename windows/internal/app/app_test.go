package app

import (
	"bytes"
	"context"
	"encoding/base64"
	"image"
	"image/color"
	"image/png"
	"os"
	"path/filepath"
	"testing"

	"github.com/egoist/mygo/ui"
)

type fakeHost struct {
	skipTaskbar bool
	openedMain  int
	quitCount   int
}

func (h *fakeHost) TitleBar(c *ui.Context) ui.TitleBar { return ui.TitleBar{} }
func (h *fakeHost) OpenMain()                          { h.openedMain++ }
func (h *fakeHost) SetSkipTaskbar(on bool)             { h.skipTaskbar = on }
func (h *fakeHost) Quit()                              { h.quitCount++ }

type fakeBackend struct {
	snap              Snapshot
	calls             []string
	quickConnectReply QuickConnectResult
}

func (b *fakeBackend) Start(appVersion string, demo bool, onSnapshot func(Snapshot)) (Snapshot, error) {
	return b.snap, nil
}
func (b *fakeBackend) Shutdown(ctx context.Context) error { return nil }
func (b *fakeBackend) SelectDevice(deviceID string) {
	b.calls = append(b.calls, "select:"+deviceID)
}
func (b *fakeBackend) ToggleFavorite(deviceID string) {
	b.calls = append(b.calls, "fav:"+deviceID)
}
func (b *fakeBackend) ConnectDevice(deviceID string) {
	b.calls = append(b.calls, "connect:"+deviceID)
}
func (b *fakeBackend) ConnectQuickCode(input string, done func(QuickConnectResult)) {
	b.calls = append(b.calls, "quick:"+input)
	if done != nil {
		done(b.quickConnectReply)
	}
}
func (b *fakeBackend) Disconnect()                     { b.calls = append(b.calls, "disconnect") }
func (b *fakeBackend) SubmitPin(pin string)            { b.calls = append(b.calls, "pin:"+pin) }
func (b *fakeBackend) CancelPin()                      { b.calls = append(b.calls, "cancel_pin") }
func (b *fakeBackend) ConfirmRetrustCert()             { b.calls = append(b.calls, "retrust") }
func (b *fakeBackend) DismissCertVerification()        { b.calls = append(b.calls, "dismiss_cert") }
func (b *fakeBackend) ClearPreemptedNotice()           { b.calls = append(b.calls, "clear_preempt") }
func (b *fakeBackend) SwitchMode(mode string)          { b.calls = append(b.calls, "mode:"+mode) }
func (b *fakeBackend) UpdateExtendPreset(p string)     { b.calls = append(b.calls, "extend:"+p) }
func (b *fakeBackend) SelectMirrorDisplay(id uint32)   { b.calls = append(b.calls, "display") }
func (b *fakeBackend) UpdateMirrorAspectMode(m string) { b.calls = append(b.calls, "aspect:"+m) }
func (b *fakeBackend) UpdateMirrorResolutionPreset(p string) {
	b.calls = append(b.calls, "mres:"+p)
}
func (b *fakeBackend) UpdateWindowResolutionPreset(p string) {
	b.calls = append(b.calls, "wres:"+p)
}
func (b *fakeBackend) UpdateQualityTier(t string) { b.calls = append(b.calls, "tier:"+t) }
func (b *fakeBackend) SetAudioToTv(on bool)       { b.calls = append(b.calls, "audio") }
func (b *fakeBackend) SetDualAudio(on bool)       { b.calls = append(b.calls, "dual_audio") }
func (b *fakeBackend) RefreshDisplays()           { b.calls = append(b.calls, "refresh_displays") }
func (b *fakeBackend) RefreshShareableWindows(done func(Snapshot)) {
	b.calls = append(b.calls, "refresh_windows")
	if done != nil {
		done(b.snap)
	}
}
func (b *fakeBackend) SelectShareableWindow(windowID uint64, done func(Snapshot)) {
	b.calls = append(b.calls, "select_window")
	id := windowID
	b.snap.SelectedWindowID = &id
	if done != nil {
		done(b.snap)
	}
}
func (b *fakeBackend) SetFixedFPS(fps uint32) { b.snap.FixedFPS = fps }

func TestSoftwareRateSelection(t *testing.T) {
	snap := sampleSnapshot()
	be := &fakeBackend{snap: snap}
	a := New(snap, be, &fakeHost{})
	tt := ui.NewTesterWith(a.View, 912, 900, ui.TesterOptions{})
	tt.Frame()
	for _, opt := range []struct {
		label string
		fps   uint32
	}{{"20 fps", 20}, {"24 fps", 24}, {"15 fps", 15}, {"30 fps", 30}, {"自动", 0}} {
		if err := tt.Click(opt.label); err != nil {
			t.Fatal(err)
		}
		tt.Frame()
		if be.snap.FixedFPS != opt.fps || a.Snap.FixedFPS != opt.fps {
			t.Fatalf("%s not applied", opt.label)
		}
	}
}

func (b *fakeBackend) SetAutoReduceResolution(on bool) {
	b.snap.AutoReduceResolution = on
	b.calls = append(b.calls, "auto_reduce")
}
func (b *fakeBackend) SetTrayOnlyMode(on bool) { b.calls = append(b.calls, "tray_only") }
func (b *fakeBackend) InstallVddDriver(done func(Snapshot)) {
	b.calls = append(b.calls, "install_vdd")
	if done != nil {
		done(b.snap)
	}
}
func (b *fakeBackend) RefreshVddStatus() { b.calls = append(b.calls, "refresh_vdd") }

func makeTestPNGDataURL(w, h int, c color.NRGBA) string {
	img := image.NewNRGBA(image.Rect(0, 0, w, h))
	for y := 0; y < h; y++ {
		for x := 0; x < w; x++ {
			col := c
			if y < 18 {
				col = color.NRGBA{R: uint8(int(c.R) * 3 / 4), G: uint8(int(c.G) * 3 / 4), B: uint8(int(c.B) * 3 / 4), A: 255}
			}
			img.SetNRGBA(x, y, col)
		}
	}
	var buf bytes.Buffer
	_ = png.Encode(&buf, img)
	return "data:image/png;base64," + base64.StdEncoding.EncodeToString(buf.Bytes())
}

func sampleSnapshot() Snapshot {
	qc1 := "001-0W3"
	qc2 := "001-13K"
	selID := "tv-4k"
	dispID := uint32(1)
	thumb1 := makeTestPNGDataURL(160, 90, color.NRGBA{R: 35, G: 96, B: 196, A: 255})
	thumb2 := makeTestPNGDataURL(160, 90, color.NRGBA{R: 38, G: 148, B: 102, A: 255})
	icon1 := makeTestPNGDataURL(24, 24, color.NRGBA{R: 10, G: 122, B: 255, A: 255})
	icon2 := makeTestPNGDataURL(24, 24, color.NRGBA{R: 22, G: 163, B: 74, A: 255})

	return Snapshot{
		Devices: []DiscoveredDevice{
			{
				ID:               "tv-4k",
				RoomName:         "QuickScreen TV",
				OrganizationName: "大会议室 A",
				Host:             "192.168.8.56",
				Port:             9870,
				MaxResolution:    "3840x2160@60",
				QuickConnectCode: &qc1,
				ResolutionSpec: DeviceResolutionSpec{
					Width: 3840, Height: 2160, RefreshRateHz: 60,
					TierBadge: "4K", DimensionsText: "3840×2160",
					CompactLabel: "4K · 3840×2160", Supports4K: true,
				},
			},
			{
				ID:               "tv-1080",
				RoomName:         "小会议室投影",
				OrganizationName: "3F 讨论间",
				Host:             "192.168.8.88",
				Port:             9870,
				MaxResolution:    "1920x1080@60",
				QuickConnectCode: &qc2,
				ResolutionSpec: DeviceResolutionSpec{
					Width: 1920, Height: 1080, RefreshRateHz: 60,
					TierBadge: "1080p", DimensionsText: "1920×1080",
					CompactLabel: "1080p · 1920×1080", Supports4K: false,
				},
			},
		},
		OfflineFavorites: []FavoriteDeviceRecord{
			{
				ID: "tv-off", RoomName: "客厅电视", Host: "192.168.8.99", Port: 9870,
				MaxResolution: "1920x1080@60",
				ResolutionSpec: DeviceResolutionSpec{
					Width: 1920, Height: 1080, RefreshRateHz: 60,
					TierBadge: "1080p", DimensionsText: "1920×1080",
					CompactLabel: "1080p · 1920×1080", Supports4K: false,
				},
			},
		},
		StarredDeviceIDs:         []string{"tv-4k", "tv-off"},
		IsScanning:               true,
		SelectedDeviceID:         &selID,
		ResolvedTargetDeviceID:   &selID,
		SessionState:             SessionState{Kind: "idle"},
		SelectedMode:             "extend",
		SelectedPreset:           "4k_hidpi",
		SupportedExtendPresets:   []string{"1080p60", "4k_hidpi", "4k_2k_hidpi", "4k60"},
		MirrorAspectMode:         "keep_native",
		MirrorResolutionPreset:   "4k",
		SupportedMirrorPresets:   []string{"1080p", "4k"},
		WindowResolutionPreset:   "4k",
		SupportedWindowPresets:   []string{"1080p", "4k"},
		QualityTier:              "high",
		QualityDetailDescription: "均衡高画质（4K 约 36 Mbps，兼顾清晰度与流畅度）",
		AudioToTvEnabled:         false,
		DualAudioEnabled:         false,
		AudioShareStatus:         AudioShareStatus{Kind: "off"},
		VddStatus:                VddStatus{Kind: "installed", Version: "1.0.0"},
		PhysicalDisplays: []PhysicalDisplayInfo{
			{ID: 1, Name: "内置显示器", Width: 2560, Height: 1600, PixelWidth: 2560, PixelHeight: 1600, IsMain: true},
			{ID: 2, Name: "Dell U2723QE", Width: 3840, Height: 2160, PixelWidth: 3840, PixelHeight: 2160, IsMain: false},
		},
		SelectedMirrorDisplayID: &dispID,
		ShareableWindows: []ShareableWindowInfo{
			{ID: 101, Title: "QuickScreen 架构方案.pptx - PowerPoint", AppName: "PowerPoint", ExeName: "POWERPNT.EXE", OwningPID: 4001, Width: 1920, Height: 1080, IsOnScreen: true, ThumbnailDataURL: &thumb1, AppIconDataURL: &icon1},
			{ID: 102, Title: "quickscreen — Visual Studio Code", AppName: "VS Code", ExeName: "Code.exe", OwningPID: 4002, Width: 1680, Height: 1050, IsOnScreen: true, ThumbnailDataURL: &thumb2, AppIconDataURL: &icon2},
		},
		Telemetry:  TelemetrySnapshot{FPS: 60, BitrateKbps: 36000, Transport: "udp", CompactRttText: "3 ms", FormattedRttText: "3.2 ms"},
		AppVersion: "1.0.26",
	}
}

func TestParseSnapshotAllStates(t *testing.T) {
	raw := `{
		"devices": [],
		"offlineFavorites": [],
		"starredDeviceIds": ["tv-1"],
		"isScanning": true,
		"sessionState": {"kind": "preempted", "by": "MacBook Pro"},
		"selectedMode": "mirror",
		"mirrorAspectMode": "fit16x9",
		"vddStatus": {"kind": "not_installed"},
		"audioShareStatus": {"kind": "video_only_silent", "reason": "系统版本低于 Win10 20348"},
		"appVersion": "1.0.26"
	}`
	snap, err := ParseSnapshot(raw)
	if err != nil {
		t.Fatalf("ParseSnapshot failed: %v", err)
	}
	if snap.SessionState.Kind != "preempted" || snap.SessionState.By != "MacBook Pro" {
		t.Fatalf("unexpected session state: %+v", snap.SessionState)
	}
	if snap.MirrorAspectMode != "fit_16x9" {
		t.Fatalf("expected fit16x9 normalized to fit_16x9, got %q", snap.MirrorAspectMode)
	}
	if snap.AudioShareStatus.Kind != "video_only_silent" {
		t.Fatalf("unexpected audio share status: %+v", snap.AudioShareStatus)
	}
}

func TestAppInteractionsAndCancelSafety(t *testing.T) {
	snap := sampleSnapshot()
	be := &fakeBackend{snap: snap}
	host := &fakeHost{}
	a := New(snap, be, host)

	// 1. Real-time optimistic favorite toggle
	if !a.Snap.IsStarred("tv-4k") {
		t.Fatal("expected tv-4k initially starred")
	}
	a.ToggleFavoriteOptimistic("tv-4k")
	if a.Snap.IsStarred("tv-4k") {
		t.Fatal("expected tv-4k immediately unstarred")
	}
	a.ToggleFavoriteOptimistic("tv-4k")
	if !a.Snap.IsStarred("tv-4k") {
		t.Fatal("expected tv-4k immediately re-starred")
	}

	// 2. Switching to app_window with no selected window opens picker and cancel reverts mode safely
	a.SwitchCastMode("app_window")
	if !a.windowPickerOpen {
		t.Fatal("expected window picker to open when switching to app_window with no window selected")
	}
	a.CancelWindowPicker()
	if a.windowPickerOpen {
		t.Fatal("expected window picker closed after cancel")
	}
	if a.Snap.SelectedMode != "extend" {
		t.Fatalf("expected cancel safety to revert mode to extend, got %q", a.Snap.SelectedMode)
	}

	// 3. Quick code invalid vs needs_window_picker transition
	a.OpenQuickConnectModal()
	a.quickInput = "001-0W3"
	be.quickConnectReply = QuickConnectResult{Status: "needs_window_picker", DeviceID: "tv-4k"}
	a.SubmitQuickConnect()
	if a.quickModalOpen {
		t.Fatal("expected quick connect modal closed on needs_window_picker")
	}
	if !a.windowPickerOpen || !a.windowPickerConnect {
		t.Fatal("expected window picker open with connectOnPick=true")
	}

	// 4. Applying snapshot with TrayOnlyMode=true notifies host SetSkipTaskbar
	next := snap
	next.TrayOnlyMode = true
	next.AutoReduceResolution = true
	a.ApplySnapshot(next)
	if !a.autoReduceCheckbox {
		t.Fatal("expected saved resolution preference to be applied")
	}
	if !host.skipTaskbar {
		t.Fatal("expected Host.SetSkipTaskbar(true) when TrayOnlyMode turns on")
	}
}

func saveSnap(t *testing.T, tt *ui.Tester, name string) {
	t.Helper()
	tt.Frame()
	dir := os.Getenv("SNAP_DIR")
	if dir == "" {
		return
	}
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	f, err := os.Create(filepath.Join(dir, name+".png"))
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	if err := png.Encode(f, tt.Image()); err != nil {
		t.Fatal(err)
	}
}

func TestSoftwareResolutionControlWhileStreaming(t *testing.T) {
	const label = "软编时自动调整分辨率"
	for _, mode := range []string{"extend", "mirror", "app_window", "native"} {
		t.Run(mode, func(t *testing.T) {
			snap := sampleSnapshot()
			snap.SelectedMode = mode
			snap.SelectedPreset = "4k60"
			snap.MirrorResolutionPreset = "4k"
			snap.WindowResolutionPreset = "4k"
			if mode == "native" {
				snap.SelectedMode = "mirror"
				snap.MirrorResolutionPreset = "native"
			}
			snap.VddStatus = VddStatus{Kind: "vmware_tools"}
			snap.SessionState = SessionState{Kind: "streaming", Session: &ActiveCastSession{
				Device: snap.Devices[0], Codec: "h264", Mode: snap.SelectedMode, Width: 3840, Height: 2160, FPS: 30,
			}}
			be := &fakeBackend{snap: snap}
			a := New(snap, be, &fakeHost{})
			tt := ui.NewTesterWith(a.View, 912, 900, ui.TesterOptions{})
			tt.Frame()
			for _, want := range []bool{true, false} {
				if err := tt.Click(label); err != nil {
					t.Fatal(err)
				}
				tt.Frame()
				if be.snap.AutoReduceResolution != want || a.Snap.AutoReduceResolution != want {
					t.Fatalf("toggle did not apply, want %v, calls %v", want, be.calls)
				}
			}
			snap.SelectedPreset = "1080p60"
			snap.MirrorResolutionPreset = "1080p"
			snap.WindowResolutionPreset = "1080p"
			a.ApplySnapshot(snap)
			tt.Frame()
			if tt.HasText(label) {
				t.Fatal("4K setting visible for 1080p")
			}
		})
	}
}

func TestSnapshots(t *testing.T) {
	// 1. Default light main window (4K TV with blue border + green 4K badge + yellow star + offline favorite)
	snap := sampleSnapshot()
	be := &fakeBackend{snap: snap}
	host := &fakeHost{}
	a := New(snap, be, host)
	tt := ui.NewTesterWith(a.View, 912, 768, ui.TesterOptions{Dark: false})
	tt.SetScale(1)
	saveSnap(t, tt, "main-extend-4k-light")

	// 2. Extend mode with driverless VDD not installed banner
	a.Snap.VddStatus = VddStatus{Kind: "not_installed"}
	saveSnap(t, tt, "main-extend-vdd-missing")

	// 3. Mirror mode with strictly 2 non-stretching aspect ratio controls
	a.Snap.VddStatus = VddStatus{Kind: "installed", Version: "1.0.0"}
	a.Snap.SelectedMode = "mirror"
	a.Snap.MirrorAspectMode = "fit_16x9"
	saveSnap(t, tt, "main-mirror-16x9")

	// 4. Active streaming state (green banner + live telemetry + dual audio + red stop pill)
	a.Snap.AudioToTvEnabled = true
	a.audioCheckbox = true
	a.Snap.SessionState = SessionState{
		Kind: "streaming",
		Session: &ActiveCastSession{
			Device: snap.Devices[0], Codec: "h265", Mode: "mirror",
			Width: 3840, Height: 2160, FPS: 60,
		},
	}
	saveSnap(t, tt, "main-streaming")

	// 5. Window picker modal (680x460) with decoded PNG thumbnails
	a.Snap.SessionState = SessionState{Kind: "idle"}
	a.Snap.SelectedMode = "app_window"
	a.OpenWindowPicker(true, "")
	winID := uint64(101)
	a.windowPickerPending = &winID
	saveSnap(t, tt, "modal-window-picker")
	a.windowPickerOpen = false

	// 6. Quick code / IP direct connect modal
	a.OpenQuickConnectModal()
	a.quickInput = "001-0W3"
	saveSnap(t, tt, "modal-quick-code")
	a.quickModalOpen = false

	// 7. PIN & TOFU cert modals (render check)
	a.Snap.SessionState = SessionState{Kind: "pin_required", Device: &snap.Devices[0], Nonce: "n1"}
	tt.Frame()
	a.Snap.SessionState = SessionState{Kind: "idle"}
	a.Snap.PendingCertVerification = &PendingCertVerification{
		ID: "c1", Device: snap.Devices[0],
		ExpectedFormatted: "AA:BB:CC:DD:EE:FF", ActualFormatted: "11:22:33:44:55:66",
	}
	tt.Frame()
	a.Snap.PendingCertVerification = nil

	// 8. Dark theme main window
	aDark := New(sampleSnapshot(), be, host)
	ttDark := ui.NewTesterWith(aDark.View, 912, 768, ui.TesterOptions{Dark: true})
	ttDark.SetScale(1)
	saveSnap(t, ttDark, "main-extend-dark")

	// 9. Tray flyout (336px) with explicit Connect buttons
	aTray := New(sampleSnapshot(), be, host)
	ttTray := ui.NewTesterWith(func(c *ui.Context) {
		aTray.TrayView(c, host.OpenMain, aTray.OpenQuickConnectModal, host.Quit)
	}, 336, 460, ui.TesterOptions{Dark: false})
	ttTray.SetScale(1)
	saveSnap(t, ttTray, "tray-flyout")
}

func TestVMwareExtendDoesNotLaunchInstaller(t *testing.T) {
	snap := sampleSnapshot()
	snap.VddStatus = VddStatus{Kind: "vmware_tools"}
	be := &fakeBackend{snap: snap}
	a := New(snap, be, &fakeHost{})
	a.TriggerPrimaryAction()
	if len(be.calls) != 1 || be.calls[0] != "connect:tv-4k" {
		t.Fatalf("expected VMware extension without driver install, got %v", be.calls)
	}
}

func TestPerformanceOptIn(t *testing.T) {
	t.Setenv("LOCALAPPDATA", t.TempDir())
	if performanceEnabled() {
		t.Fatal("expected opt-in")
	}
	if err := setPerformanceEnabled(true); err != nil {
		t.Fatal(err)
	}
	if !New(Snapshot{}, nil, nil).performanceCheckbox {
		t.Fatal("setting lost on restart")
	}
	if err := setPerformanceEnabled(false); err != nil {
		t.Fatal(err)
	}
	if performanceEnabled() {
		t.Fatal("logging still enabled")
	}
	t.Setenv("LOCALAPPDATA", "")
	if setPerformanceEnabled(true) == nil {
		t.Fatal("missing base directory")
	}
}

func (b *fakeBackend) SetAudioQuality(hz uint32) {
	b.calls = append(b.calls, "audioQuality")
	b.snap.AudioQualityHz = hz
}

func TestAudioQualitySelectionWhileStreaming(t *testing.T) {
	be := &fakeBackend{}
	a := New(Snapshot{}, be, nil)
	if a.audioQualityChoice != "24 kHz · 80 kbps（默认）" {
		t.Fatalf("old snapshot needs the default, got %q", a.audioQualityChoice)
	}
	s, err := ParseSnapshot("{\"audioToTvEnabled\":true,\"audioQualityHz\":48000,\"sessionState\":{\"kind\":\"streaming\"}}")
	if err != nil {
		t.Fatal(err)
	}
	a.ApplySnapshot(s)
	if a.audioQualityChoice != "48 kHz · 160 kbps" {
		t.Fatal(a.audioQualityChoice)
	}
	for i, hz := range []uint32{16000, 24000, 32000, 48000} {
		a.selectAudioQuality([]string{"16 kHz · 48 kbps", "24 kHz · 80 kbps（默认）", "32 kHz 等效 · 112 kbps", "48 kHz · 160 kbps"}[i])
		if a.Snap.AudioQualityHz != hz || be.snap.AudioQualityHz != hz || !a.Snap.AudioToTvEnabled {
			t.Fatal("unexpected quality / route", hz, be.snap.AudioQualityHz)
		}
	}
	a.selectAudioQuality("invalid")
	if len(be.calls) != 4 {
		t.Fatal(be.calls)
	}
}

func TestAudioQualityMenusWhileStreaming(t *testing.T) {
	for _, tray := range []bool{false, true} {
		snap := sampleSnapshot()
		snap.SessionState = SessionState{Kind: "streaming", Session: &ActiveCastSession{
			Device: snap.Devices[0], Codec: "h264", Mode: "mirror", Width: 1920, Height: 1080, FPS: 30,
		}}
		snap.SelectedMode = "mirror"
		snap.AudioToTvEnabled = true
		be := &fakeBackend{snap: snap}
		host := &fakeHost{}
		a := New(snap, be, host)
		tt := ui.NewTesterWith(a.View, 912, 1100, ui.TesterOptions{})
		if tray {
			tt = ui.NewTesterWith(func(c *ui.Context) {
				a.TrayView(c, host.OpenMain, a.OpenQuickConnectModal, host.Quit)
			}, 336, 460, ui.TesterOptions{})
		}
		tt.Frame()
		if err := tt.Click("24 kHz · 80 kbps（默认）"); err != nil {
			t.Fatal(tray, err, tt.Texts())
		}
		tt.Frame()
		if err := tt.Click("32 kHz 等效 · 112 kbps"); err != nil {
			t.Fatal(tray, err, tt.Texts())
		}
		tt.Frame()
		if be.snap.AudioQualityHz != 32000 || !tt.HasText("32 kHz 等效采用 48 kHz 编码，音频带宽限制为 16 kHz。") {
			t.Fatalf("tray=%v, quality=%v, controls %v", tray, be.snap.AudioQualityHz, tt.Texts())
		}
		snap.AudioToTvEnabled = false
		a.ApplySnapshot(snap)
		tt.Frame()
		if tt.HasText("音质（双声道）") {
			t.Fatalf("tray=%v, disabled selector still visible", tray)
		}
	}
}
