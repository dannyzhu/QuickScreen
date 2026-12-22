package airplay

import (
	"bytes"
	"context"
	"encoding/binary"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
	"time"
)

// Reproduce the desktop launch flags without a LAN announcement or sender.
func TestStagedHiddenHelperRemainsResponsive(t *testing.T) {
	if os.Getenv("QS_TEST_AIRPLAY_PIPE") != "1" {
		t.Skip("requires the bundled helper beside this test")
	}
	me, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 12*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, filepath.Join(filepath.Dir(me), "quickscreen-airplay.exe"), "QuickScreen Windows", "02:23:45:67:89:AF")
	cmd.Dir = filepath.Dir(me)
	hideConsole(cmd)
	in, err := cmd.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	out, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() {
		in.Close()
		if err := cmd.Wait(); err != nil {
			t.Errorf("helper exit 0x%08X (%v)", uint32(cmd.ProcessState.ExitCode()), err)
		}
	}()
	for _, want := range []byte{'N', 'D', 'R', 'K', 'K'} {
		if want == 'K' {
			if _, err := io.WriteString(in, "Q\n"); err != nil {
				t.Fatal(err)
			}
		}
		k, data, err := read(out)
		if err != nil || k != want || (k == 'K') != (len(data) == 0) {
			t.Fatalf("expected %c, received 0x%02x (%v)", want, k, err)
		}
		if k == 'K' {
			time.Sleep(time.Second)
		}
	}
}

func TestAirPlayResumePositionTravelsWithURL(t *testing.T) {
	r := new(Receiver)
	r.port.Store(7123)
	var events []Event
	pipe := new(bytes.Buffer)
	for _, body := range []string{"NaN\nhttp://localhost:7123/master.m3u8", "4.611\nhttp://localhost:7123/master.m3u8"} {
		pipe.WriteByte('J')
		binary.Write(pipe, binary.BigEndian, uint32(len(body)))
		pipe.WriteString(body)
	}
	r.readEvents(pipe, func(e Event) { events = append(events, e) })
	if len(events) != 1 || events[0].Kind != "url" || !r.LocalPlaylist(events[0].URL) || events[0].Value != 4.611 {
		t.Fatal("missing atomic AirPlay resume")
	}
}
