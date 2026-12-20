package app

import (
	"context"
	"encoding/json"
	"net/url"
	"strings"
	"time"
)

type qualityRequest struct {
	Action      string `json:"action"`
	RunID       uint32 `json:"run_id"`
	Host        string `json:"host"`
	Port        uint16 `json:"port"`
	WebPort     uint16 `json:"web_port"`
	DeviceID    string `json:"device_id"`
	MaxRes      string `json:"max_res"`
	Fingerprint string `json:"fingerprint"`
	PIN         string `json:"pin"`
}
type qualityResult struct {
	LocalOnly       bool   `json:"local_only"`
	Mismatch        bool   `json:"identity_mismatch"`
	Summary         string `json:"summary"`
	Detail          string `json:"detail"`
	SuggestedHeight uint32 `json:"suggested_height"`
	SuggestedFPS    uint32 `json:"suggested_fps"`
	CanTest         bool   `json:"can_test"`
	RequiresPIN     bool   `json:"requires_pin"`
	Reachable       bool   `json:"reachable"`
	Verified        string `json:"verified_fingerprint"`
}
type toolsBackend interface {
	Quality(qualityRequest, func(qualityResult))
	ResolveTarget(string, func(string))
	Profile(string, string, uint32, uint32, func(string))
}

func (b *EngineBackend) Quality(req qualityRequest, done func(qualityResult)) {
	go func() {
		data, _ := json.Marshal(req)
		raw, err := b.eng.Quality(string(data))
		if done == nil {
			return
		}
		var result qualityResult
		if err != nil || json.Unmarshal([]byte(raw), &result) != nil {
			result = qualityResult{Summary: "操作未完成，请检查目标状态后重试。"}
		}
		if result.Verified != "" || result.Mismatch {
			b.publishJSON(b.eng.GetState())
		}
		b.dispatch(func() { done(result) })
	}()
}

func (b *EngineBackend) ResolveTarget(input string, done func(string)) {
	go func() {
		raw, err := b.eng.ResolveTarget(context.Background(), input)
		b.toolSnapshot(raw, err, done)
	}()
}
func (b *EngineBackend) Profile(id, action string, height, fps uint32, done func(string)) {
	go func() {
		raw, err := b.eng.DeviceProfile(id, action, height, fps)
		b.toolSnapshot(raw, err, done)
	}()
}
func (b *EngineBackend) toolSnapshot(raw string, err error, done func(string)) {
	var message string
	if err != nil {
		message = err.Error()
	} else {
		b.publishJSON(raw, nil)
	}
	b.dispatch(func() { done(message) })
}

// A report belongs to an endpoint and its declared capabilities, not its room name.
type qualityTarget struct {
	id, host, resolution, codecs, version string
	port, web                             uint16
	busy, pin                             bool
}
type desktopTools struct {
	target                                               qualityTarget
	runID                                                uint32
	running, details, fullPrompt, profilePrompt, pending bool
	pin, profileError                                    string
	report                                               qualityResult
	expires                                              time.Time
	serverOn, serverPending                              bool
	serverMessage                                        string
}

func (a *App) currentTarget() qualityTarget {
	d := a.Snap.ResolvedTargetDevice()
	if a.Snap.DiagnosticTarget != nil {
		d = a.Snap.DiagnosticTarget
	}
	if d == nil || a.Snap.SelectedDeviceID == nil || d.ID != *a.Snap.SelectedDeviceID ||
		a.Snap.IsActiveOrConnecting() || a.Snap.PendingCertVerification != nil {
		return qualityTarget{}
	}
	web := d.WebPort
	if web == 0 {
		web = 9980
	}
	return qualityTarget{d.ID, d.Host, d.MaxResolution, d.CodecCaps + strings.Join(d.SupportedCodecs, ","), d.AppVersion, d.Port, web, d.IsBusy, d.RequiresPin}
}

func (a *App) updateTools(wasBusy bool) {
	be, ok := a.Be.(toolsBackend)
	if !ok {
		return
	}
	busy := a.Snap.IsActiveOrConnecting()
	if busy != wasBusy {
		action := "idle"
		if busy {
			action = "busy"
		}
		be.Quality(qualityRequest{Action: action}, nil)
	}
	t := a.currentTarget()
	if t == a.tools.target {
		return
	}
	a.cancelQuality()
	a.tools.target = t
	a.tools.report = qualityResult{}
	a.tools.profileError = ""
	a.tools.profilePrompt = false
	if t.id != "" {
		a.startQuality(false)
	}
}

func (a *App) cancelQuality() {
	s := &a.tools
	if be, ok := a.Be.(toolsBackend); ok && s.running {
		be.Quality(qualityRequest{Action: "cancel", RunID: s.runID}, nil)
	}
	s.running = false
	s.pin = ""
	s.fullPrompt = false
}

func (a *App) startQuality(full bool) {
	be, ok := a.Be.(toolsBackend)
	s := &a.tools
	t := a.currentTarget()
	if !ok || t.id == "" || t != s.target || s.running || (full && (t.busy || !s.report.Reachable || !s.report.CanTest)) {
		return
	}
	action := "quick"
	if full {
		action = "full"
	}
	s.runID++
	if s.runID == 0 {
		s.runID++
	}
	id := s.runID
	req := qualityRequest{Action: action, RunID: id, DeviceID: t.id, Host: t.host, Port: t.port, WebPort: t.web, MaxRes: t.resolution, Fingerprint: a.Snap.TargetFingerprint}
	if full && s.report.Verified != "" {
		req.Fingerprint = s.report.Verified
	}
	if full && s.report.RequiresPIN {
		req.PIN = s.pin
	}
	s.running = true
	s.fullPrompt = false
	s.pin = ""
	s.report = qualityResult{}
	be.Quality(req, func(report qualityResult) {
		if s.runID != id || !s.running || t != a.currentTarget() {
			return
		}
		s.running = false
		s.report = report
		s.expires = time.Now().Add(5 * time.Minute)
		if full {
			s.details = true
		}
	})
}

func (a *App) profile(action string) {
	be, ok := a.Be.(toolsBackend)
	s := &a.tools
	t := a.currentTarget()
	if !ok || t.id == "" || t != s.target || s.pending {
		return
	}
	var height, fps uint32
	if action == "once" || action == "recommend" {
		if time.Now().After(s.expires) {
			s.report = qualityResult{Summary: "建议已过期，请重新检测。"}
			return
		}
		height = s.report.SuggestedHeight
		fps = s.report.SuggestedFPS
	}
	s.pending = true
	s.profilePrompt = false
	be.Profile(t.id, action, height, fps, func(message string) {
		s.pending = false
		if t == a.currentTarget() {
			s.profileError = message
		}
	})
}

func (a *App) resolveForQuality() {
	be, ok := a.Be.(toolsBackend)
	if !ok || a.quickSubmitting || a.Snap.IsActiveOrConnecting() {
		return
	}
	a.quickSubmitting = true
	a.quickError = ""
	be.ResolveTarget(strings.TrimSpace(a.quickInput), func(message string) {
		a.quickSubmitting = false
		a.quickError = message
		if message == "" {
			a.quickModalOpen = false
			a.quickInput = ""
		}
	})
}

type webHost interface{ OpenSettings(string) error }

func (a *App) RefreshServer() { a.server("status") }

func (a *App) server(action string) {
	be, ok := a.Be.(toolsBackend)
	s := &a.tools
	if !ok || s.serverPending {
		return
	}
	s.serverPending = true
	be.Quality(qualityRequest{Action: action}, func(report qualityResult) {
		s.serverPending = false
		s.serverMessage = report.Summary
		if action == "settings" {
			u, err := url.Parse(report.Summary)
			host, supported := a.Host.(webHost)
			if err == nil && u.Scheme == "http" && u.Hostname() == "127.0.0.1" && u.Port() != "" && u.User == nil && supported {
				s.serverMessage = ""
				if host.OpenSettings(report.Summary) != nil {
					s.serverMessage = "未能打开本机设置，请检查默认浏览器。"
				}
			}
			return
		}
		s.serverOn = strings.HasPrefix(report.Summary, "运行中")
	})
}
