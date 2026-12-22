package player

import (
	"os"
	"testing"
	"time"
)

func TestSessionControlsAndClose(t *testing.T) {
	if os.Getenv("QS_TEST_WINDOWS_PLAYER") != "1" {
		t.Skip("requires staged libmpv and Windows")
	}
	p, e := Open(0)
	if e != nil {
		t.Fatal(e)
	}
	defer p.Close()
	if p.Play("file:///private.mp4") == nil {
		t.Fatal("accepted local file")
	}
	if p.Rate(3) == nil {
		t.Fatal("accepted unsupported rate")
	}
	if e := p.Volume(35, true); e != nil {
		t.Fatal(e)
	}
	if e := p.Audio(make([]byte, 1920), 48000, 2, 0); e != nil {
		t.Fatal(e)
	}
	for i := 1; i < 24; i++ {
		if e := p.Audio(make([]byte, 1920), 48000, 2, uint32(i*10)); e != nil {
			t.Fatal(e)
		}
		time.Sleep(10 * time.Millisecond)
	}
	if !p.Status().Playing {
		t.Fatal("no audio session")
	}
	p.Stop()
	if p.Status().Playing {
		t.Fatal("audio session did not stop")
	}
	p.Close()
	if p.Video([]byte{0, 0, 1, 0x67}, "h264", 0, true) == nil {
		t.Fatal("accepted after close")
	}
}

func testDecoder(t *testing.T) *Player {
	t.Helper()
	p, err := Open(0)
	if err != nil {
		t.Fatal(err)
	}
	return p
}
