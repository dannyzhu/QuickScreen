package player

import (
	"bytes"
	"io"
	"testing"
	"time"
)

func TestLiveVideoPrefersNewKeyWithoutBreakingReadAndCancels(t *testing.T) {
	v := NewStream()
	v.Push([]byte("header"), 1, true)
	buf := make([]byte, 3)
	if n, _ := v.Read(buf); n != 3 || string(buf) != "hea" {
		t.Fatal(n)
	}
	for range 100 {
		v.Push([]byte("delta"), 2, false)
	}
	v.Push([]byte("new"), 3, true)
	b := make([]byte, 6)
	if _, err := io.ReadFull(v, b); err != nil || !bytes.Equal(b, []byte("dernew")) {
		t.Fatal(err, string(b))
	}
	done := make(chan error, 1)
	go func() { _, err := v.Read(b); done <- err }()
	v.Close()
	select {
	case e := <-done:
		if e != io.EOF {
			t.Fatal(e)
		}
	case <-time.After(time.Second):
		t.Fatal("reader stuck")
	}
}
func TestPCMPrerollJitterAndCatchup(t *testing.T) {
	j := NewJitter(48000, 2)
	packet := bytes.Repeat([]byte{0xff, 0x7f, 0x80, 0x00}, 480)
	t0 := time.Now()
	for i := range 2 {
		j.Push(packet, uint32(10*i), t0.Add(time.Duration(i)*time.Millisecond*10))
	}
	if b, _ := j.Pull(100); len(b) > 0 {
		t.Fatal("no preroll")
	}
	for i := 2; i < 5; i++ {
		j.Push(packet, uint32(10*i), t0.Add(time.Duration(i)*time.Millisecond*10))
	}
	b, pts := j.Pull(50)
	if pts != 0 || len(b) != 1920 || b[1901] != 0x3f || b[1902] != 0x40 {
		t.Fatal(pts, len(b))
	}
	j.Push(packet, 50, t0.Add(100*time.Millisecond))
	for i := 6; i < 28; i++ {
		j.Push(packet, uint32(i*10), t0.Add(101*time.Millisecond))
	}
	for range 10 {
		j.Pull(100)
	}
	st := j.Stats()
	if st.TargetMS <= 40 || st.BufferedMS >= 170 || st.FasterMS == 0 || st.Underruns != 0 {
		t.Fatal(st)
	}
}

func TestMirrorSpreadsEarlyPicturesAndRebasesAfterStillFrame(t *testing.T) {
	s := NewMirrorStream()
	defer s.Close()
	for i, pts := range []uint32{^uint32(0) - 10, 22, 55, 88, 121, 154, 1500} {
		if !s.Push([]byte{byte(i)}, pts, i == 0) {
			t.Fatal("dropped")
		}
	}
	b := make([]byte, 1)
	started := time.Now()
	for i := 0; i < 6; i++ {
		if _, err := s.Read(b); err != nil || b[0] != byte(i) {
			t.Fatal(i, b, err)
		}
	}
	if time.Since(started) < 60*time.Millisecond {
		t.Fatal("burst was not paced")
	}
	start := time.Now()
	s.Read(b)
	if time.Since(start) > 50*time.Millisecond || b[0] != 6 {
		t.Fatal("paused clock not reset")
	}
}
