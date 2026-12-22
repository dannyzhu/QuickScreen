//go:build receiverprobe && (windows || darwin)

package player

import (
	"os"
	"runtime"
	"testing"
	"time"

	"quickscreen/internal/direct"
)

func TestDirectThroughToDecoder(t *testing.T) {
	if runtime.GOOS == "darwin" && os.Getenv("QS_TEST_MPV") == "" || runtime.GOOS == "windows" && os.Getenv("QS_TEST_WINDOWS_PLAYER") != "1" {
		t.Skip("requires libmpv")
	}
	p := testDecoder(t)
	defer p.Close()
	rx, err := direct.Start(direct.Config{Directory: t.TempDir(), IP: "127.0.0.1", Codecs: "h264", FirstLocked: true})
	if err != nil {
		t.Fatal(err)
	}
	defer rx.Close()
	done := make(chan error, 1)
	go func() { done <- direct.SendProbe("127.0.0.1", rx.TCPPort) }()
	var units direct.AccessUnits
	pictures, keys := 0, 0
	var first time.Duration
	start := time.Now()
	for i := 0; i < 150; i++ {
		f, ok := rx.PollVideo(1500)
		if !ok {
			t.Fatal("missing frame", i)
		}
		if !units.Prepare(&f) {
			continue
		}
		if f.Key {
			keys++
		}
		if err := p.Video(f.Data, "h264", f.PTS, f.Key); err != nil {
			t.Fatal(err)
		}
		if v := p.Status(); v.Width == 1280 && v.Height == 720 && v.Position > 0 {
			if pictures == 0 {
				first = time.Since(start)
				if err := p.OSD("QuickScreen 性能与链路调试\n投屏状态  Direct · 播放中\n质量延迟  质量 优秀"); err != nil {
					t.Fatal(err)
				}
			} else if pictures == 5 {
				if err := p.OSD(""); err != nil {
					t.Fatal(err)
				}
			}
			pictures++
		}
	}
	if e := <-done; e != nil {
		t.Fatal(e)
	}
	t.Logf("IDRs %d · samples after first picture %d · first %v", keys, pictures, first)
	if keys != 5 || pictures < 120 || first > time.Second {
		t.Fail()
	}
}

func TestMirrorSingleChangeAfterStillFrame(t *testing.T) {
	if runtime.GOOS == "darwin" && os.Getenv("QS_TEST_MPV") == "" || runtime.GOOS == "windows" && os.Getenv("QS_TEST_WINDOWS_PLAYER") != "1" {
		t.Skip("requires libmpv")
	}
	p := testDecoder(t)
	defer p.Close()
	for i, frame := range direct.MirrorProbe()[:2] {
		if _, err := p.MirrorVideo(frame, "h264", uint32(i*1000), i == 0); err != nil {
			t.Fatal(err)
		}
		for start := time.Now(); ; {
			st := p.Status()
			if st.Width == 1280 && (i == 0 || st.Position > 0) {
				break
			}
			if time.Since(start) > time.Second {
				t.Fatalf("picture %d still waiting at %.3fs: %s", i+1, st.Position, st.Details)
			}
			time.Sleep(time.Millisecond * 10)
		}
	}
}

// One keyframe, followed by a burst of deltas and no further updates.
func TestMirrorBurstRetainsFinalPicture(t *testing.T) {
	if runtime.GOOS == "darwin" && os.Getenv("QS_TEST_MPV") == "" || runtime.GOOS == "windows" && os.Getenv("QS_TEST_WINDOWS_PLAYER") != "1" {
		t.Skip("requires libmpv")
	}
	p := testDecoder(t)
	defer p.Close()
	for i, frame := range direct.MirrorProbe() {
		room, err := p.MirrorVideo(frame, "h264", uint32(i*1000/30), i == 0)
		if err != nil {
			t.Fatalf("frame %d: %v", i+1, err)
		}
		if room != nil {
			select {
			case <-room:
			case <-time.After(3 * time.Second):
				t.Fatal("decoder stopped consuming")
			}
		}
	}
	for start := time.Now(); time.Since(start) < 2*time.Second; {
		status := p.Status()
		if status.Width == 1280 && status.FPS*status.Position >= 28.9 {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatal("last picture never displayed", p.Status())
}
