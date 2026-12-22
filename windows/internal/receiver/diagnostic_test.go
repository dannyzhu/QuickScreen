package receiver

import (
	"testing"
	"time"
)

func TestIdleDecoderOnlyRunsForAuthorizedProbe(t *testing.T) {
	s := New(t.TempDir(), "test")
	defer s.Close()
	s.SetScreens([]Screen{{ID: "sample", Width: 1920, Height: 1080, LogicalWidth: 1920, LogicalHeight: 1080, Hz: 60}}, "sample")
	if e := s.Start("127.0.0.1", 0); e != nil {
		t.Fatal(e)
	}
	s.mu.Lock()
	l := s.lan
	l.enableDecoder()
	done := l.decoderDone
	s.mu.Unlock()
	if done == nil {
		t.Fatal("decoder missing")
	}
	if err := s.Configure(map[string]any{"diagnostics": false}); err != nil {
		t.Fatal(err)
	}
	select {
	case <-done:
	case <-time.After(time.Second):
		t.Fatal("diagnostic worker outlived authorization")
	}
	if s.Status().Visible() || s.Status().Busy {
		t.Fatal("probe showed a window")
	}
}
