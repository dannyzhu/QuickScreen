package app

import (
	"testing"
	"time"

	"github.com/egoist/mygo/ui"
)

type recordedProfile struct {
	device, action string
	height, fps    uint32
}

type fakeTools struct {
	fakeBackend
	requests []qualityRequest
	results  []func(qualityResult)
	inputs   []string
	profiles []recordedProfile
}

func (b *fakeTools) Quality(q qualityRequest, done func(qualityResult)) {
	b.requests = append(b.requests, q)
	b.results = append(b.results, done)
}
func (b *fakeTools) ResolveTarget(input string, done func(string)) {
	b.inputs = append(b.inputs, input)
	done("")
}
func (b *fakeTools) Profile(id, action string, height, fps uint32, done func(string)) {
	b.profiles = append(b.profiles, recordedProfile{id, action, height, fps})
	done("")
}
func TestQualityIndependentOfServerAndStaleRequests(t *testing.T) {
	snap := sampleSnapshot()
	b := &fakeTools{}
	a := New(Snapshot{}, b, &fakeHost{})
	if len(b.requests) > 0 || a.tools.serverOn {
		t.Fatal("started server or scanned unselected devices")
	}
	snap.TargetFingerprint = "pinned"
	a.ApplySnapshot(snap)
	a.ApplySnapshot(snap)
	if len(b.requests) != 1 || b.requests[0].Action != "quick" || b.requests[0].DeviceID != "tv-4k" || b.requests[0].Fingerprint != "pinned" || b.requests[0].WebPort != 9980 {
		t.Fatal(b.requests)
	}
	a.SelectDevice("tv-1080")
	a.ApplySnapshot(a.Snap)
	if len(b.requests) != 3 || b.requests[1].Action != "cancel" || b.requests[1].RunID != b.requests[0].RunID || b.requests[2].DeviceID != "tv-1080" || b.requests[2].Fingerprint != "" {
		t.Fatal(b.requests)
	}
	b.results[0](qualityResult{Summary: "stale"})
	if !a.tools.running || a.tools.report.Summary != "" {
		t.Fatal("old result applied")
	}
	b.results[2](qualityResult{Reachable: true, RequiresPIN: true, CanTest: true})
	a.tools.pin = "1234"
	a.startQuality(true)
	a.startQuality(true)
	if len(b.requests) != 4 || b.requests[3].PIN != "1234" || b.requests[3].Action != "full" || a.tools.pin != "" {
		t.Fatal("PIN or repeated measurement")
	}
	snap = a.Snap
	snap.SessionState.Kind = "connecting"
	a.ApplySnapshot(snap)
	if a.tools.running || b.requests[4].Action != "busy" || b.requests[5].Action != "cancel" {
		t.Fatal(b.requests)
	}
	b.results[3](qualityResult{Summary: "late"})
	if a.tools.report.Summary != "" {
		t.Fatal("applied during casting")
	}
	snap.SessionState.Kind = "idle"
	snap.Devices = nil
	a.ApplySnapshot(snap)
	if b.requests[6].Action != "idle" || len(b.requests) != 7 {
		t.Fatal(b.requests)
	}
}

func TestManualDiagnosisAndRecommendationNeverStartCast(t *testing.T) {
	b := &fakeTools{}
	a := New(Snapshot{}, b, &fakeHost{})
	a.quickInput = " 192.168.8.56 "
	a.resolveForQuality()
	if len(b.inputs) != 1 || b.inputs[0] != "192.168.8.56" || len(b.calls) != 0 {
		t.Fatal("manual diagnosis opened a cast")
	}
	snap := sampleSnapshot()
	snap.ProfileStatus = "enabled"
	a.ApplySnapshot(snap)
	b.results[0](qualityResult{Reachable: true, CanTest: true, Summary: "仅连接"})
	a.startQuality(true)
	b.results[1](qualityResult{Reachable: true, SuggestedHeight: 1080, SuggestedFPS: 30})
	if a.Snap.SelectedPreset != "4k_hidpi" || len(b.profiles) != 0 {
		t.Fatal("auto-applied recommendation")
	}
	a.profile("once")
	if len(b.profiles) != 1 || b.profiles[0].device != "tv-4k" || b.profiles[0].action != "once" || b.profiles[0].height != 1080 || b.profiles[0].fps != 30 || len(b.calls) != 0 {
		t.Fatal(b.profiles)
	}
	a.tools.expires = time.Now().Add(-time.Minute)
	a.profile("recommend")
	if len(b.profiles) != 1 {
		t.Fatal("applied expired recommendation")
	}
}

type testWebHost struct {
	fakeHost
	opened string
}

func (h *testWebHost) OpenSettings(u string) error { h.opened = u; return nil }

func TestServerOnlyExplicitAndSettingsLocal(t *testing.T) {
	b := &fakeTools{}
	h := &testWebHost{}
	a := New(Snapshot{}, b, h)
	a.server("settings")
	b.results[0](qualityResult{Summary: "http://127.0.0.1:55001/"})
	if h.opened == "" || a.tools.serverOn || len(b.requests) != 1 {
		t.Fatal("settings must not enable server")
	}
	h.opened = ""
	a.server("settings")
	b.results[1](qualityResult{Summary: "http://127.0.0.1:55001@evil.invalid/"})
	if h.opened != "" {
		t.Fatal("non-local browser destination")
	}
	a.server("start")
	b.results[2](qualityResult{Summary: "运行中"})
	if !a.tools.serverOn {
		t.Fatal("server not on")
	}
	a.server("stop")
	b.results[3](qualityResult{Summary: "已关闭"})
	if a.tools.serverOn {
		t.Fatal("server still on")
	}
}

func TestToolsControlsAtSmallWindow(t *testing.T) {
	snap := sampleSnapshot()
	snap.ProfileStatus = "enabled"
	b := &fakeTools{}
	a := New(Snapshot{}, b, &fakeHost{})
	a.ApplySnapshot(snap)
	b.results[0](qualityResult{Summary: "连接正常", Detail: "离屏解码未测", CanTest: true, Reachable: true, RequiresPIN: true})
	a.tools.fullPrompt = true
	a.tools.profilePrompt = true
	tt := ui.NewTesterWith(a.View, 760, 600, ui.TesterOptions{Dark: true})
	tt.Frame()
	for _, label := range []string{"连接质量", "开始检测", "本机接收 · 诊断服务"} {
		if !tt.HasText(label) {
			t.Fatalf("missing control %q", label)
		}
	}
}
