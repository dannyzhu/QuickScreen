//go:build darwin || windows

package direct

import (
	"bytes"
	"testing"
	"time"
)

func TestQuickCodeUsesControlPort(t *testing.T) {
	if got := QuickCode("192.168.1.1", 9870); got != "000-40G" {
		t.Fatal(got)
	}
	if QuickCode("192.168.1.1", 9880) == QuickCode("192.168.1.1", 9870) {
		t.Fatal("ignored control port")
	}
	if QuickCode("192.0.2.1", 9870) != "" {
		t.Fatal("non-private address exposed a code")
	}
	if QuickCode("192.168.1.1\x00bad", 9870) != "" {
		t.Fatal("truncated input")
	}
}

func TestStableIdentityAndRestart(t *testing.T) {
	cfg := Config{Directory: t.TempDir(), IP: "127.0.0.1", PIN: "1234", Codecs: "h264", FirstLocked: true}
	r, err := Start(cfg)
	if err != nil {
		t.Fatal(err)
	}
	defer r.Close()
	if r.TCPPort == 0 || r.UDPPort == 0 || len(r.Fingerprint) != 64 {
		t.Fatalf("bad address or fingerprint")
	}
	if err := r.SetPolicy("invalid", false); err == nil {
		t.Fatal("accepted bad PIN")
	}
	if err := r.SetPolicy("1234\x00oops", false); err == nil {
		t.Fatal("accepted truncated PIN")
	}
	if err := r.SetPolicy("", false); err != nil {
		t.Fatal(err)
	}
	r.Close()
	if err := r.SetPolicy("", true); err == nil {
		t.Fatal("closed receiver still active")
	}
	next, err := Start(cfg)
	if err != nil {
		t.Fatal(err)
	}
	defer next.Close()
	if next.Fingerprint != r.Fingerprint {
		t.Fatal("identity changed")
	}
	if _, err = Start(Config{IP: "127.0.0.1"}); err == nil {
		t.Fatal("started without persistent identity")
	}
}

func loopback(t *testing.T) *Receiver {
	t.Helper()
	r, err := Start(Config{IP: "127.0.0.1", Directory: t.TempDir(), Codecs: "h264", FirstLocked: true})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(r.Close)
	return r
}

func bindSender(t *testing.T, fn any, name string) {
	t.Helper()
	if err := bind(fn, "qs_sender_"+name); err != nil {
		t.Fatal(err)
	}
}

func connect(t *testing.T, r *Receiver, pin string, tcp bool) uintptr {
	t.Helper()
	var start func(string, uint16, string, *byte, uint8, *uint32) uintptr
	var stop func(uintptr)
	bindSender(t, &start, "connect")
	bindSender(t, &stop, "disconnect")
	var mode uint32
	h := start("127.0.0.1", r.TCPPort, "synthetic", optional(pin), asFlag(tcp), &mode)
	if h != 0 {
		t.Cleanup(func() { stop(h) })
	}
	return h
}

func waitEvent(t *testing.T, r *Receiver, kind string) Event {
	t.Helper()
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		if e, ok := r.PollEvent(100); ok && e.Type == kind {
			return e
		}
	}
	t.Fatalf("no %s", kind)
	return Event{}
}

func requireOK(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}

func TestAdmissionDisplayAndPreemption(t *testing.T) {
	r := loopback(t)
	if r.Stats() != nil {
		t.Fatal("idle stats")
	}
	requireOK(t, r.SetPolicy("4821", true))
	if connect(t, r, "", false) != 0 {
		t.Fatal("bypassed PIN")
	}
	requireOK(t, r.SetBusy("DLNA"))
	if connect(t, r, "4821", false) != 0 {
		t.Fatal("bypassed first lock")
	}
	requireOK(t, r.SetBusy(""))
	display := map[string]any{"id": "monitor-1", "width": 3840, "height": 2160, "logicalWidth": 1920, "logicalHeight": 1080, "hz": 60}
	requireOK(t, r.SetDisplayState(map[string]any{"current": display, "choices": []any{display}}))
	h := connect(t, r, "4821", false)
	if h == 0 {
		t.Fatal("can't connect")
	}
	e := waitEvent(t, r, "session_started")
	if e.SessionID == "" || e.Codec != "h264" || e.Width != 1920 || !e.AudioEnabled {
		t.Fatalf("bad handshake %+v", e)
	}
	if waitEvent(t, r, "transport_selected").Transport != "udp" {
		t.Fatal("no UDP")
	}
	var selectDisplay func(uintptr, string) int32
	bindSender(t, &selectDisplay, "select_display")
	requireOK(t, status(selectDisplay(h, "monitor-1")))
	if waitEvent(t, r, "select_display").ID != "monitor-1" {
		t.Fatal("wrong monitor")
	}
	if len(r.Stats()) == 0 || r.Stats()["client_name"] != nil || r.Stats()["client_id"] != nil {
		t.Fatal("missing or unsanitized stats")
	}
	requireOK(t, r.RequestKeyframe())
	requireOK(t, r.Preempt("AirPlay"))
	if waitEvent(t, r, "session_ended").SessionID != e.SessionID {
		t.Fatal("ended wrong session")
	}
}

func TestAudioWhileVideoIsBlocked(t *testing.T) {
	for _, tcp := range []bool{false, true} {
		t.Run(map[bool]string{false: "UDP", true: "TCP"}[tcp], func(t *testing.T) {
			r := loopback(t)
			h := connect(t, r, "", tcp)
			if h == 0 {
				t.Fatal("not connected")
			}
			waitEvent(t, r, "session_started")
			if got := waitEvent(t, r, "transport_selected").Transport; got != map[bool]string{false: "udp", true: "tcp_fallback"}[tcp] {
				t.Fatal(got)
			}
			var quality func(uintptr, uint32) int32
			var audio func(uintptr, uint32, uint32, *byte, uintptr) int32
			var video func(uintptr, uint32, uint32, uint8, uint8, *byte, uintptr) int32
			bindSender(t, &quality, "set_audio_quality")
			bindSender(t, &audio, "send_audio")
			bindSender(t, &video, "send_video")
			requireOK(t, status(quality(h, 24000)))
			picture := make(chan Frame, 1)
			go func() { f, _ := r.PollVideo(4000); picture <- f }()
			pcm := bytes.Repeat([]byte{0, 12, 0, 12}, 480)
			for n := uint32(1); n <= 4; n++ {
				requireOK(t, status(audio(h, n, 10*n, &pcm[0], uintptr(len(pcm)))))
				f, ok := r.PollAudio(1000)
				if !ok || len(f.Data) != 1920 || f.PTS > 10*n || 10*n-f.PTS > 4 {
					t.Fatalf("audio n=%d len=%d pts=%d stats=%v", n, len(f.Data), f.PTS, r.Stats())
				}
			}
			if stats := r.Stats(); stats["audio_codec"] != "opus" || stats["audio_sample_rate"] != float64(24000) || stats["rx_audio_frames"] != float64(4) {
				t.Fatalf("unexpected audio stats %v", stats)
			}
			payload := bytes.Repeat([]byte{0, 0, 0, 1, 0x65}, 500)
			requireOK(t, status(video(h, 1, 50, 1, 1, &payload[0], uintptr(len(payload)))))
			f := <-picture
			if !f.Key || !f.Config || f.ID != 1 || f.PTS != 50 || !bytes.Equal(payload, f.Data) {
				t.Fatal("video data mismatch")
			}
			requireOK(t, r.Disconnect())
			waitEvent(t, r, "session_ended")
		})
	}
}

func TestCloseInterruptsPollers(t *testing.T) {
	r := loopback(t)
	done := make(chan bool, 3)
	go func() { _, ok := r.PollEvent(10000); done <- ok }()
	go func() { _, ok := r.PollVideo(10000); done <- ok }()
	go func() { _, ok := r.PollAudio(10000); done <- ok }()
	time.Sleep(20 * time.Millisecond)
	r.Close()
	for range 3 {
		select {
		case ok := <-done:
			if ok {
				t.Fatal("stale data after Close")
			}
		case <-time.After(time.Second):
			t.Fatal("poller still blocked")
		}
	}
}

func TestDiagnosticsAndDecoderSamples(t *testing.T) {
	r := loopback(t)
	requireOK(t, r.AttachDiagnosticDecoder())
	if r.SetDiagnostics("", true) == nil {
		t.Fatal("diagnostic id required")
	}
	requireOK(t, r.SetDiagnostics("test-device", true))
	if _, n := r.PollDiagnostic(make([]byte, 128)); n != -1 {
		t.Fatalf("expected idle, got %d", n)
	}
	if err := r.ReportDiagnostic(1, 10, 2000, 1); err == nil {
		t.Fatal("accepted stale diagnostic")
	}
	requireOK(t, r.SetDiagnostics("", false))
	if connect(t, r, "", true) == 0 {
		t.Fatal("not connected")
	}
	e := waitEvent(t, r, "session_started")
	sample := map[string]any{"input": 2, "released": 1, "rendered_callbacks": 1, "dropped": 0, "pli": 0, "decode_avg_us": 3000, "jitter_us": 500}
	if r.DecoderSample("old-session", sample) == nil {
		t.Fatal("accepted stale sample")
	}
	requireOK(t, r.DecoderSample(e.SessionID, sample))
}
