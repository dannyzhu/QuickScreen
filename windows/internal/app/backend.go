package app

import (
	"context"
	"log"
	"sync"
	"sync/atomic"
	"time"

	"quickscreen/internal/qsengine"
)

// QuickConnectResult mirrors qsengine.QuickConnectOutcome with parsed Snapshot.
type QuickConnectResult struct {
	Status     string
	DeviceID   string
	DeviceName string
	Error      string
	Snapshot   *Snapshot
}

// Backend abstracts the Rust qsengine native module so the UI can run against both
// the live native engine and deterministic in-memory test doubles.
type Backend interface {
	Start(appVersion string, demo bool, onSnapshot func(Snapshot)) (Snapshot, error)
	Shutdown(ctx context.Context) error

	SelectDevice(deviceID string)
	ToggleFavorite(deviceID string)
	ConnectDevice(deviceID string)
	ConnectQuickCode(input string, done func(QuickConnectResult))
	Disconnect()
	SubmitPin(pin string)
	CancelPin()
	ConfirmRetrustCert()
	DismissCertVerification()
	ClearPreemptedNotice()

	SwitchMode(mode string)
	UpdateExtendPreset(preset string)
	SelectMirrorDisplay(displayID uint32)
	UpdateMirrorAspectMode(aspectMode string)
	UpdateMirrorResolutionPreset(preset string)
	UpdateWindowResolutionPreset(preset string)
	UpdateQualityTier(tier string)
	SetAudioToTv(enabled bool)
	SetAudioQuality(hz uint32)
	SetDualAudio(enabled bool)

	RefreshDisplays()
	RefreshShareableWindows(done func(Snapshot))
	SelectShareableWindow(windowID uint64, done func(Snapshot))
	SetTrayOnlyMode(enabled bool)
	SetFixedFPS(fps uint32)
	SetAutoReduceResolution(enabled bool)
	InstallVddDriver(done func(Snapshot))
	RefreshVddStatus()
}

// EngineBackend adapts qsengine.Engine to Backend, executing all potentially blocking
// Rust calls off the UI thread and marshaling snapshots back via dispatch.
type EngineBackend struct {
	eng      qsengine.Engine
	dispatch func(func())

	mu                  sync.Mutex
	onSnapshot          func(Snapshot)
	watchStop           context.CancelFunc
	audioQualityMu      sync.Mutex
	audioQualityRequest atomic.Uint64
}

// NewEngineBackend creates a Backend backed by a qsengine.Engine.
// dispatch must run its callback on the UI main thread (e.g., mygo.RunOnMain + invalidate).
func NewEngineBackend(eng qsengine.Engine, dispatch func(func())) *EngineBackend {
	return &EngineBackend{
		eng:      eng,
		dispatch: dispatch,
	}
}

func (b *EngineBackend) publishJSON(raw string, err error) {
	if err != nil {
		log.Printf("[QuickScreen] engine call error: %v", err)
		return
	}
	if raw == "" {
		return
	}
	snap, perr := ParseSnapshot(raw)
	if perr != nil {
		log.Printf("[QuickScreen] snapshot parse error: %v", perr)
		return
	}
	b.mu.Lock()
	cb := b.onSnapshot
	b.mu.Unlock()
	if cb == nil {
		return
	}
	b.dispatch(func() {
		cb(snap)
	})
}

func (b *EngineBackend) Start(appVersion string, demo bool, onSnapshot func(Snapshot)) (Snapshot, error) {
	b.mu.Lock()
	b.onSnapshot = onSnapshot
	b.mu.Unlock()

	raw, err := b.eng.Start(appVersion, demo)
	if err != nil {
		return Snapshot{}, err
	}
	snap, err := ParseSnapshot(raw)
	if err != nil {
		return Snapshot{}, err
	}

	watchCtx, cancel := context.WithCancel(context.Background())
	b.mu.Lock()
	b.watchStop = cancel
	b.mu.Unlock()

	go func() {
		for s, serr := range b.eng.WatchState(watchCtx) {
			if serr != nil {
				if watchCtx.Err() == nil {
					log.Printf("[QuickScreen] watch state error: %v", serr)
				}
				return
			}
			b.publishJSON(s, nil)
		}
	}()

	return snap, nil
}

func (b *EngineBackend) Shutdown(ctx context.Context) error {
	b.mu.Lock()
	cancel := b.watchStop
	b.watchStop = nil
	b.mu.Unlock()
	if cancel != nil {
		cancel()
	}
	if ctx == nil {
		var c context.CancelFunc
		ctx, c = context.WithTimeout(context.Background(), 3*time.Second)
		defer c()
	}
	return b.eng.Shutdown(ctx)
}

func (b *EngineBackend) SelectDevice(deviceID string) {
	go func() {
		raw, err := b.eng.SelectDevice(deviceID)
		b.publishJSON(raw, err)
	}()
}

func (b *EngineBackend) ToggleFavorite(deviceID string) {
	go func() {
		raw, err := b.eng.ToggleFavorite(deviceID)
		b.publishJSON(raw, err)
	}()
}

func (b *EngineBackend) ConnectDevice(deviceID string) {
	go func() {
		raw, err := b.eng.ConnectDevice(context.Background(), deviceID)
		b.publishJSON(raw, err)
	}()
}

func (b *EngineBackend) ConnectQuickCode(input string, done func(QuickConnectResult)) {
	go func() {
		out, err := b.eng.ConnectQuickCode(context.Background(), input)
		res := QuickConnectResult{
			Status:     out.Status,
			DeviceID:   out.DeviceID,
			DeviceName: out.DeviceName,
			Error:      out.Error,
		}
		if err != nil {
			res.Status = "invalid"
			res.Error = err.Error()
		}
		if out.StateJSON != "" {
			if snap, perr := ParseSnapshot(out.StateJSON); perr == nil {
				res.Snapshot = &snap
				b.publishJSON(out.StateJSON, nil)
			}
		}
		if done != nil {
			b.dispatch(func() {
				done(res)
			})
		}
	}()
}

func (b *EngineBackend) Disconnect() {
	go func() {
		raw, err := b.eng.Disconnect(context.Background())
		b.publishJSON(raw, err)
	}()
}

func (b *EngineBackend) SubmitPin(pin string) {
	go func() {
		raw, err := b.eng.SubmitPin(context.Background(), pin)
		b.publishJSON(raw, err)
	}()
}

func (b *EngineBackend) CancelPin() {
	go func() {
		raw, err := b.eng.CancelPin(context.Background())
		b.publishJSON(raw, err)
	}()
}

func (b *EngineBackend) ConfirmRetrustCert() {
	go func() {
		raw, err := b.eng.ConfirmRetrustCert(context.Background())
		b.publishJSON(raw, err)
	}()
}

func (b *EngineBackend) DismissCertVerification() {
	go func() {
		raw, err := b.eng.DismissCertVerification()
		b.publishJSON(raw, err)
	}()
}

func (b *EngineBackend) ClearPreemptedNotice() {
	go func() {
		raw, err := b.eng.ClearPreemptedNotice()
		b.publishJSON(raw, err)
	}()
}

func (b *EngineBackend) SwitchMode(mode string) {
	go func() {
		raw, err := b.eng.SwitchMode(context.Background(), mode)
		b.publishJSON(raw, err)
	}()
}

func (b *EngineBackend) UpdateExtendPreset(preset string) {
	go func() {
		raw, err := b.eng.UpdateExtendPreset(context.Background(), preset)
		b.publishJSON(raw, err)
	}()
}

func (b *EngineBackend) SelectMirrorDisplay(displayID uint32) {
	go func() {
		raw, err := b.eng.SelectMirrorDisplay(context.Background(), displayID)
		b.publishJSON(raw, err)
	}()
}

func (b *EngineBackend) UpdateMirrorAspectMode(aspectMode string) {
	go func() {
		raw, err := b.eng.UpdateMirrorAspectMode(context.Background(), aspectMode)
		b.publishJSON(raw, err)
	}()
}

func (b *EngineBackend) UpdateMirrorResolutionPreset(preset string) {
	go func() {
		raw, err := b.eng.UpdateMirrorResolutionPreset(context.Background(), preset)
		b.publishJSON(raw, err)
	}()
}

func (b *EngineBackend) UpdateWindowResolutionPreset(preset string) {
	go func() {
		raw, err := b.eng.UpdateWindowResolutionPreset(context.Background(), preset)
		b.publishJSON(raw, err)
	}()
}

func (b *EngineBackend) UpdateQualityTier(tier string) {
	go func() {
		raw, err := b.eng.UpdateQualityTier(tier)
		b.publishJSON(raw, err)
	}()
}

func (b *EngineBackend) SetAudioToTv(enabled bool) {
	go func() {
		raw, err := b.eng.SetAudioToTv(context.Background(), enabled)
		b.publishJSON(raw, err)
	}()
}

func (b *EngineBackend) SetAudioQuality(hz uint32) {
	request := b.audioQualityRequest.Add(1)
	go func() {
		b.audioQualityMu.Lock()
		defer b.audioQualityMu.Unlock()
		if request != b.audioQualityRequest.Load() {
			return
		}
		raw, err := b.eng.SetAudioQuality(context.Background(), hz)
		if request == b.audioQualityRequest.Load() {
			b.publishJSON(raw, err)
		}
	}()
}

func (b *EngineBackend) SetDualAudio(enabled bool) {
	go func() {
		raw, err := b.eng.SetDualAudio(enabled)
		b.publishJSON(raw, err)
	}()
}

func (b *EngineBackend) RefreshDisplays() {
	go func() {
		raw, err := b.eng.RefreshDisplays()
		b.publishJSON(raw, err)
	}()
}

func (b *EngineBackend) RefreshShareableWindows(done func(Snapshot)) {
	go func() {
		raw, err := b.eng.RefreshShareableWindows(context.Background())
		b.publishJSON(raw, err)
		if err == nil && done != nil {
			if snap, perr := ParseSnapshot(raw); perr == nil {
				b.dispatch(func() {
					done(snap)
				})
			}
		}
	}()
}

func (b *EngineBackend) SelectShareableWindow(windowID uint64, done func(Snapshot)) {
	go func() {
		raw, err := b.eng.SelectShareableWindow(context.Background(), windowID)
		b.publishJSON(raw, err)
		if err == nil && done != nil {
			if snap, perr := ParseSnapshot(raw); perr == nil {
				b.dispatch(func() {
					done(snap)
				})
			}
		}
	}()
}

func (b *EngineBackend) SetTrayOnlyMode(enabled bool) {
	go func() {
		raw, err := b.eng.SetTrayOnlyMode(enabled)
		b.publishJSON(raw, err)
	}()
}

func (b *EngineBackend) SetFixedFPS(fps uint32) {
	go func() {
		raw, err := b.eng.SetFixedFPS(fps)
		b.publishJSON(raw, err)
	}()
}

func (b *EngineBackend) SetAutoReduceResolution(enabled bool) {
	go func() {
		raw, err := b.eng.SetAutoReduceResolution(enabled)
		b.publishJSON(raw, err)
	}()
}

func (b *EngineBackend) InstallVddDriver(done func(Snapshot)) {
	go func() {
		raw, err := b.eng.InstallVddDriver(context.Background())
		b.publishJSON(raw, err)
		if done != nil {
			var snap Snapshot
			if err == nil && raw != "" {
				snap, _ = ParseSnapshot(raw)
			}
			b.dispatch(func() {
				done(snap)
			})
		}
	}()
}

func (b *EngineBackend) RefreshVddStatus() {
	go func() {
		raw, err := b.eng.RefreshVddStatus()
		b.publishJSON(raw, err)
	}()
}
