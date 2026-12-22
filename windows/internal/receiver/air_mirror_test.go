package receiver_test

import (
	"os"
	"quickscreen/internal/receiver"
	"testing"
	"time"
)

// The fixture sends a burst followed by paced delta frames, then stays still.
// Require progress at the decoder, not just a successful connection or size.
func TestAirPlayMirrorKeepsMovingAfterStartupBurst(t *testing.T) {
	host := os.Getenv("QS_TEST_MIRROR_HOST")
	if host == "" {
		t.Skip("requires staged mirror fixture")
	}
	s := receiver.New(t.TempDir(), "test")
	defer s.Close()
	s.SetScreens([]receiver.Screen{{ID: "test", Width: 1920, Height: 1080, LogicalWidth: 1920, LogicalHeight: 1080, Hz: 60}}, "test")
	if err := s.Configure(map[string]any{"name": "QuickScreen Mirror Test"}); err != nil {
		t.Fatal(err)
	}
	if err := s.Start(host, 0); err != nil {
		t.Fatal(err)
	}
	var last receiver.State
	for start := time.Now(); time.Since(start) < 1800*time.Millisecond; {
		last = s.Tick()
		if last.Source == "AirPlay" && last.Media.Width == 1280 && last.Media.FPS > 0 && last.Media.Position*last.Media.FPS >= 28.9 {
			t.Logf("last picture %.3fs, %s", last.Media.Position, last.Media.Details)
			s.End()
			if s.Status().Video {
				t.Fatal("video still visible after end")
			}
			return
		}
		time.Sleep(15 * time.Millisecond)
	}
	t.Fatalf("mirror stuck at %.3fs, expected frame 30, %s", last.Media.Position, last.Media.Details)
}
