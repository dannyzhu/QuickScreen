// Package qsengine is the MyGo Rust native module bridging the native MyGo UI
// to the Rust quickscreen-win-kit + quickscreen-win-sys + quickscreen-core
// discovery, capture, encoding, audio, VDD, and transport engine.
package qsengine

import (
	"context"
	"iter"

	"github.com/egoist/mygo/native"
)

// ErrEngine reports a runtime or protocol error from the Rust QuickScreen engine.
var ErrEngine = native.NewError("engine")

// QuickConnectOutcome is the result of resolving and connecting a Quick Code or IP[:port].
type QuickConnectOutcome struct {
	// Status is "connected", "needs_window_picker", "cancelled", or "invalid".
	Status     string
	DeviceID   string
	DeviceName string
	Error      string
	StateJSON  string
}

// Engine exposes the QuickScreen Rust coordinator to Go.
//
//mygo:native
type Engine interface {
	// RunMuteWatchdog blocks until parentPID exits and restores stale system mute if needed.
	RunMuteWatchdog(parentPID uint32)
	// RecoverStaleMute recovers any stale mute_guard.json from a previous crash on startup.
	RecoverStaleMute() string

	// Start initializes the Rust AppCoordinator (real native backends or demo backends),
	// starts mDNS discovery and offline-favorite bootstrap probing, and returns the initial
	// UiAppStateSnapshot JSON.
	Start(appVersion string, demo bool) (string, error)
	// Shutdown stops discovery/probing and cleanly disconnects any active cast session
	// (releasing VDD, restoring 16:9 display settings, and restoring MuteGuardian).
	Shutdown(ctx context.Context) error

	// GetState returns the current UiAppStateSnapshot serialized as JSON.
	GetState() (string, error)
	// WatchState streams UiAppStateSnapshot JSON updates whenever discovery, session state,
	// favorites, displays, windows, or telemetry change.
	WatchState(ctx context.Context) iter.Seq2[string, error]

	Quality(request string) (string, error)
	DeviceProfile(deviceID string, action string, height uint32, fps uint32) (string, error)
	ResolveTarget(ctx context.Context, input string) (string, error)
	SelectDevice(deviceID string) (string, error)
	ToggleFavorite(deviceID string) (string, error)
	ConnectDevice(ctx context.Context, deviceID string) (string, error)
	ConnectQuickCode(ctx context.Context, input string) (QuickConnectOutcome, error)
	Disconnect(ctx context.Context) (string, error)
	SubmitPin(ctx context.Context, pin string) (string, error)
	CancelPin(ctx context.Context) (string, error)
	ConfirmRetrustCert(ctx context.Context) (string, error)
	DismissCertVerification() (string, error)
	ClearPreemptedNotice() (string, error)

	SwitchMode(ctx context.Context, mode string) (string, error)
	UpdateExtendPreset(ctx context.Context, preset string) (string, error)
	SelectMirrorDisplay(ctx context.Context, displayID uint32) (string, error)
	UpdateMirrorAspectMode(ctx context.Context, aspectMode string) (string, error)
	UpdateMirrorResolutionPreset(ctx context.Context, preset string) (string, error)
	UpdateWindowResolutionPreset(ctx context.Context, preset string) (string, error)
	UpdateQualityTier(tier string) (string, error)
	SetAudioToTv(ctx context.Context, enabled bool) (string, error)
	SetAudioQuality(ctx context.Context, hz uint32) (string, error)
	SetDualAudio(enabled bool) (string, error)

	RefreshDisplays() (string, error)
	RefreshShareableWindows(ctx context.Context) (string, error)
	SelectShareableWindow(ctx context.Context, windowID uint64) (string, error)
	SetTrayOnlyMode(enabled bool) (string, error)
	SetFixedFPS(fps uint32) (string, error)
	SetAutoReduceResolution(enabled bool) (string, error)
	InstallVddDriver(ctx context.Context) (string, error)
	RefreshVddStatus() (string, error)
}
