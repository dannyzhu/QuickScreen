//go:build receiverprobe && (windows || darwin)

package direct

import (
	"testing"
	"time"
)

func TestSilentReceiverProbe(t *testing.T) {
	r := loopback(t)
	done := make(chan error, 1)
	go func() { done <- SendProbe("127.0.0.1", r.TCPPort) }()
	e := waitEvent(t, r, "session_started")
	if e.Width != 1280 || e.Height != 720 || e.FPS != 30 || e.AudioEnabled || e.Codec != "h264" {
		t.Fatalf("invalid probe handshake %+v", e)
	}
	start := time.Now()
	for n := 0; n < 150; n++ {
		f, ok := r.PollVideo(1000)
		if !ok || f.PTS != uint32(n*1000/30) || len(f.Data) < 5 || f.Key != (n%30 == 0) || f.Config != f.Key {
			t.Fatalf("frame %d pts=%d key=%v", n, f.PTS, f.Key)
		}
	}
	if elapsed := time.Since(start); elapsed < 4500*time.Millisecond || elapsed > 7*time.Second {
		t.Fatal(elapsed)
	}
	requireOK(t, <-done)
	waitEvent(t, r, "session_ended")
}
