package main

import (
	"testing"
	"time"
)

type fakeFlyout struct {
	closed      bool
	invalidated int
	onClosed    func()
}

func (f *fakeFlyout) Close() {
	if f.closed {
		return
	}
	f.closed = true
	if f.onClosed != nil {
		f.onClosed()
	}
}

func (f *fakeFlyout) Invalidate() { f.invalidated++ }

func (f *fakeFlyout) OnClosed(fn func()) func() {
	f.onClosed = fn
	return func() { f.onClosed = nil }
}

func TestTrayFlyoutToggleAndBounceGuard(t *testing.T) {
	now := time.Unix(1_700_000_000, 0)
	var created []*fakeFlyout
	ctl := newTrayFlyoutController(func() trayFlyoutWindow {
		f := &fakeFlyout{}
		created = append(created, f)
		return f
	})
	ctl.nowFn = func() time.Time { return now }

	// First click opens flyout
	ctl.Toggle()
	if len(created) != 1 || created[0].closed {
		t.Fatalf("expected 1 open flyout, got %d", len(created))
	}

	ctl.Invalidate()
	if created[0].invalidated != 1 {
		t.Fatalf("expected Invalidate forwarded to open flyout")
	}

	// Simulate external dismissal (clicking outside)
	created[0].Close()

	// Immediate bounce within guard window must be ignored
	now = now.Add(50 * time.Millisecond)
	ctl.Toggle()
	if len(created) != 1 {
		t.Fatalf("expected reopen bounce within 120ms to be ignored")
	}

	// After guard window, next click opens a fresh flyout
	now = now.Add(150 * time.Millisecond)
	ctl.Toggle()
	if len(created) != 2 || created[1].closed {
		t.Fatalf("expected fresh flyout after guard window, got %d", len(created))
	}

	// Second click toggles closed
	ctl.Toggle()
	if !created[1].closed {
		t.Fatalf("expected second click to close flyout")
	}
}

func TestParseMuteWatchdogPID(t *testing.T) {
	if pid, ok := parseMuteWatchdogPID([]string{"--restore-mute-watchdog", "4242"}); !ok || pid != 4242 {
		t.Fatalf("expected pid=4242 ok=true, got pid=%d ok=%v", pid, ok)
	}
	if pid, ok := parseMuteWatchdogPID([]string{"--restore-mute-watchdog=9001"}); !ok || pid != 9001 {
		t.Fatalf("expected pid=9001 ok=true, got pid=%d ok=%v", pid, ok)
	}
	if _, ok := parseMuteWatchdogPID([]string{"--demo"}); ok {
		t.Fatalf("did not expect --demo to match watchdog flag")
	}
}
