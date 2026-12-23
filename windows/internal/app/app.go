package app

import (
	"quickscreen/internal/receiver"
	"slices"
	"strings"

	"github.com/egoist/mygo/ui"
)

// Host provides desktop windowing actions to the platform-agnostic MyGo UI.
type Host interface {
	TitleBar(c *ui.Context) ui.TitleBar
	OpenMain()
	SetSkipTaskbar(on bool)
	Quit()
}

// App owns the main-thread QuickScreen UI state. Only the UI main thread touches it.
type App struct {
	Updates                    Updates
	Receive                    receiver.State
	OnReceive                  func(action string, changes map[string]any)
	receivingTab, trayReceiver bool
	screenLabel                string
	tools                      desktopTools
	Snap                       Snapshot
	Be                         Backend
	Host                       Host
	Bitmaps                    *bitmapCache

	// Quick Code / IP dialog state
	quickModalOpen   bool
	quickInput       string
	quickError       string
	quickSubmitting  bool
	quickInputHandle ui.Handle

	// Window Picker dialog state
	windowPickerOpen    bool
	windowPickerSearch  string
	windowPickerApp     string // "" means all apps
	windowPickerPending *uint64
	windowPickerConnect bool   // true if confirming should immediately start cast
	windowPickerPrevMod string // non-empty if user switched into app_window solely to pick
	windowPickerLoading bool
	windowSearchHandle  ui.Handle

	// 4-digit PIN dialog state
	pinInput       string
	pinLastNonce   string
	pinInputHandle ui.Handle

	// VDD driver installation progress state
	installingVdd bool

	// Dropdown selection mirrors (bound to ui.Select)
	extendPresetChoice   string
	receiverScreenChoice string
	desktopScaleChoice   string
	mirrorDisplayLabel   string
	mirrorResChoice      string
	windowResChoice      string
	audioCheckbox        bool
	audioQualityChoice   string
	dualAudioCheckbox    bool
	trayOnlyCheckbox     bool
	autoReduceCheckbox   bool
	performanceCheckbox  bool
}

// New constructs the App UI controller with an initial Snapshot and Backend.
func New(initial Snapshot, be Backend, host Host) *App {
	a := &App{
		Snap:                initial,
		Be:                  be,
		Host:                host,
		Bitmaps:             newBitmapCache(),
		performanceCheckbox: performanceEnabled(),
	}
	a.syncControlsFromSnapshot()
	return a
}

// ApplySnapshot updates the UI state from a new Rust coordinator snapshot on the main thread.
func (a *App) ApplySnapshot(next Snapshot) {
	wasBusy := a.Snap.IsActiveOrConnecting()
	prevTrayOnly := a.Snap.TrayOnlyMode
	a.Snap = next
	a.updateTools(wasBusy)
	a.syncControlsFromSnapshot()

	if next.SessionState.Kind == "pin_required" {
		if next.SessionState.Nonce != a.pinLastNonce {
			a.pinLastNonce = next.SessionState.Nonce
			a.pinInput = ""
		}
	} else {
		a.pinLastNonce = ""
		a.pinInput = ""
	}

	if a.Host != nil && next.TrayOnlyMode != prevTrayOnly {
		a.Host.SetSkipTaskbar(next.TrayOnlyMode)
	}
}

func (a *App) syncControlsFromSnapshot() {
	a.extendPresetChoice = ExtendPresetLabel(a.Snap.SelectedPreset)
	a.syncDisplayControls()
	a.mirrorResChoice = ResolutionPresetLabel(a.Snap.MirrorResolutionPreset)
	a.windowResChoice = ResolutionPresetLabel(a.Snap.WindowResolutionPreset)
	a.audioCheckbox = a.Snap.AudioToTvEnabled
	a.audioQualityChoice = audioQualityLabel(a.Snap.AudioQualityHz)
	a.dualAudioCheckbox = a.Snap.DualAudioEnabled
	a.trayOnlyCheckbox = a.Snap.TrayOnlyMode
	a.autoReduceCheckbox = a.Snap.AutoReduceResolution
	if d := a.Snap.SelectedMirrorDisplay(); d != nil {
		a.mirrorDisplayLabel = displayOptionLabel(*d)
	} else {
		a.mirrorDisplayLabel = ""
	}
}

func (a *App) applyTheme(c *ui.Context) *Palette {
	sys := c.Theme()
	p := &lightPal
	if sys.Dark {
		p = &darkPal
	}
	c.SetTheme(themeFor(sys, p))
	return p
}

// ToggleFavoriteOptimistic updates StarredDeviceIDs immediately for instant visual star feedback,
// then persists via the Rust backend (whose snapshot confirms the authoritative state).
func (a *App) ToggleFavoriteOptimistic(deviceID string) {
	if idx := slices.Index(a.Snap.StarredDeviceIDs, deviceID); idx >= 0 {
		a.Snap.StarredDeviceIDs = slices.Delete(a.Snap.StarredDeviceIDs, idx, idx+1)
		// Also drop from OfflineFavorites immediately if unstarring an offline device.
		a.Snap.OfflineFavorites = slices.DeleteFunc(a.Snap.OfflineFavorites, func(f FavoriteDeviceRecord) bool {
			return f.ID == deviceID
		})
	} else {
		a.Snap.StarredDeviceIDs = append(a.Snap.StarredDeviceIDs, deviceID)
	}
	if a.Be != nil {
		a.Be.ToggleFavorite(deviceID)
	}
}

// SelectDevice updates selection immediately and notifies Rust.
func (a *App) SelectDevice(deviceID string) {
	if a.Snap.IsActiveOrConnecting() {
		return
	}
	a.cancelQuality()
	a.tools.target = qualityTarget{}
	a.tools.report = qualityResult{}
	a.tools.profileError = ""
	a.Snap.DiagnosticTarget = nil
	a.Snap.ProfileStatus = ""
	a.Snap.ProfileNotice = ""
	a.Snap.TargetFingerprint = ""
	idCopy := deviceID
	a.Snap.SelectedDeviceID = &idCopy
	isOnline := false
	for _, d := range a.Snap.Devices {
		if d.ID == deviceID {
			isOnline = true
			break
		}
	}
	if isOnline {
		a.Snap.ResolvedTargetDeviceID = &idCopy
		a.Snap.IsSelectedDeviceOffline = false
	} else {
		a.Snap.ResolvedTargetDeviceID = nil
		a.Snap.IsSelectedDeviceOffline = true
	}
	if a.Be != nil {
		a.Be.SelectDevice(deviceID)
	}
}

// OpenQuickConnectModal opens the Quick Code / IP direct connect modal.
func (a *App) OpenQuickConnectModal() {
	a.quickModalOpen = true
	a.quickError = ""
	a.quickSubmitting = false
}

// SubmitQuickConnect resolves the Quick Code / IP input via the Rust backend.
func (a *App) SubmitQuickConnect() {
	trimmed := strings.TrimSpace(a.quickInput)
	if trimmed == "" {
		a.quickError = "请输入 6 位快连码或 IP 地址。"
		return
	}
	a.quickError = ""
	a.quickSubmitting = true
	if a.Be == nil {
		a.quickSubmitting = false
		return
	}
	a.Be.ConnectQuickCode(trimmed, func(res QuickConnectResult) {
		a.quickSubmitting = false
		if res.Snapshot != nil {
			a.ApplySnapshot(*res.Snapshot)
		}
		switch res.Status {
		case "connected", "diagnostic":
			a.quickModalOpen = false
			a.quickInput = ""
			a.quickError = ""
		case "needs_window_picker":
			a.quickModalOpen = false
			a.quickInput = ""
			a.quickError = ""
			a.OpenWindowPicker(true, "")
		case "cancelled":
			a.quickModalOpen = false
		default:
			if strings.TrimSpace(res.Error) != "" {
				a.quickError = res.Error
			} else {
				a.quickError = "无法解析或连接该快连码 / IP 地址。"
			}
		}
	})
}

// OpenWindowPicker refreshes shareable windows and opens the Window Picker modal.
func (a *App) OpenWindowPicker(connectOnPick bool, prevMode string) {
	a.windowPickerOpen = true
	a.windowPickerSearch = ""
	a.windowPickerApp = ""
	a.windowPickerConnect = connectOnPick
	a.windowPickerPrevMod = prevMode
	if a.Snap.SelectedWindowID != nil {
		id := *a.Snap.SelectedWindowID
		a.windowPickerPending = &id
	} else {
		a.windowPickerPending = nil
	}
	a.RefreshWindows()
}

// RefreshWindows triggers async window enumeration on the Rust backend.
func (a *App) RefreshWindows() {
	if a.Be == nil {
		return
	}
	a.windowPickerLoading = true
	a.Be.RefreshShareableWindows(func(snap Snapshot) {
		a.windowPickerLoading = false
		a.ApplySnapshot(snap)
	})
}

// CancelWindowPicker closes the Window Picker cleanly without breaking any active stream.
func (a *App) CancelWindowPicker() {
	prevMode := a.windowPickerPrevMod
	a.windowPickerOpen = false
	a.windowPickerConnect = false
	a.windowPickerPrevMod = ""
	a.windowPickerPending = nil

	// Cancel safety: if the user switched into app_window with no window selected
	// and cancelled before choosing one, restore their previous mode cleanly.
	if prevMode != "" && a.Snap.SelectedMode == "app_window" && a.Snap.SelectedWindowID == nil {
		a.Snap.SelectedMode = prevMode
		if a.Be != nil {
			a.Be.SwitchMode(prevMode)
		}
	}
}

// ConfirmWindowPicker commits the chosen window and optionally initiates casting.
func (a *App) ConfirmWindowPicker() {
	if a.windowPickerPending == nil {
		return
	}
	winID := *a.windowPickerPending
	shouldConnect := a.windowPickerConnect
	a.windowPickerOpen = false
	a.windowPickerConnect = false
	a.windowPickerPrevMod = ""

	winIDCopy := winID
	a.Snap.SelectedWindowID = &winIDCopy

	if a.Be == nil {
		return
	}
	a.Be.SelectShareableWindow(winID, func(snap Snapshot) {
		a.ApplySnapshot(snap)
		if shouldConnect {
			if target := a.Snap.ResolvedTargetDevice(); target != nil && !a.Snap.IsActiveOrConnecting() {
				a.Be.ConnectDevice(target.ID)
			}
		}
	})
}

// SwitchCastMode switches between mirror, extend, and app_window modes.
func (a *App) SwitchCastMode(mode string) {
	prevMode := a.Snap.SelectedMode
	if prevMode == mode {
		return
	}
	a.Snap.SelectedMode = mode
	if a.Be != nil {
		a.Be.SwitchMode(mode)
	}
	if mode == "app_window" && a.Snap.SelectedWindowID == nil {
		a.OpenWindowPicker(a.Snap.SessionState.Kind == "streaming", prevMode)
	}
}

// InstallVdd triggers elevated IddCx virtual display driver installation asynchronously.
func (a *App) InstallVdd() {
	if a.installingVdd || a.Be == nil {
		return
	}
	a.installingVdd = true
	a.Snap.LastError = nil
	a.Be.InstallVddDriver(func(snap Snapshot) {
		a.installingVdd = false
		if snap.AppVersion != "" || snap.VddStatus.Kind != "" {
			a.ApplySnapshot(snap)
		}
	})
}

// TriggerPrimaryAction executes the right-column large primary CTA pill button.
func (a *App) TriggerPrimaryAction() {
	if a.Snap.IsActiveOrConnecting() {
		if a.Be != nil {
			a.Be.Disconnect()
		}
		return
	}
	if a.Snap.SelectedMode == "extend" && !a.Snap.VddStatus.canExtend() {
		a.InstallVdd()
		return
	}
	if a.Snap.IsSelectedDeviceOffline {
		return
	}
	target := a.Snap.ResolvedTargetDevice()
	if target == nil {
		a.OpenQuickConnectModal()
		return
	}
	if a.Snap.SelectedMode == "app_window" && a.Snap.SelectedWindowID == nil {
		a.OpenWindowPicker(true, "")
		return
	}
	if a.Be != nil {
		a.Be.ConnectDevice(target.ID)
	}
}

func displayOptionLabel(d PhysicalDisplayInfo) string {
	mainTag := ""
	if d.IsMain {
		mainTag = "（主屏）"
	}
	name := strings.TrimSpace(d.Name)
	if name == "" {
		name = "显示器"
	}
	return name + mainTag + " · " + formatDims(d.Width, d.Height)
}

func formatDims(w, h uint32) string {
	return itoaU32(w) + "×" + itoaU32(h)
}

func itoaU32(n uint32) string {
	if n == 0 {
		return "0"
	}
	var buf [12]byte
	i := len(buf)
	for n > 0 {
		i--
		buf[i] = byte('0' + n%10)
		n /= 10
	}
	return string(buf[i:])
}
