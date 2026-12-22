package receiver_test

import (
	"os"
	"quickscreen/internal/receiver"
	"strings"
	"testing"
	"time"
)

// Run only in an isolated staging directory with a helper that exits once
// after publishing its ready record, then forwards to the real helper.
func TestAirPlayRecoversAfterReadyExit(t *testing.T) {
	host := os.Getenv("QS_TEST_AIRPLAY_EXIT_HOST")
	if host == "" {
		t.Skip("requires staged exit-once adapter and local test interface")
	}
	s := receiver.New(t.TempDir(), "test")
	defer s.Close()
	s.SetScreens([]receiver.Screen{{ID: "test", Width: 1920, Height: 1080, LogicalWidth: 1920, LogicalHeight: 1080, Hz: 60}}, "test")
	if err := s.Configure(map[string]any{"name": "QuickScreen Recovery Test"}); err != nil {
		t.Fatal(err)
	}
	if err := s.Start(host, 0); err != nil {
		t.Fatal(err)
	}
	initial := s.Status()
	var failed bool
	for start := time.Now(); time.Since(start) < 2800*time.Millisecond; {
		v := s.Tick()
		if !v.DirectReady || !v.DLNAReady || v.ControlPort != initial.ControlPort || v.Visible() {
			t.Fatal("interrupted other receiver functions")
		}
		if !v.AirReady {
			if !strings.Contains(v.Warning, "0x00000011") {
				t.Errorf("lost helper exit status: %s", v.Warning)
				return
			}
			failed = true
		}
		if failed && v.AirReady && v.Warning == "" {
			return
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatalf("AirPlay unavailable after helper exit (observed=%v): %s", failed, s.Status().Warning)
}

func TestRefreshRetriesOnlyFailedAirPlay(t *testing.T) {
	host := os.Getenv("QS_TEST_AIRPLAY_EXIT_HOST")
	if host == "" {
		t.Skip("requires isolated helper")
	}
	s := receiver.New(t.TempDir(), "test")
	defer s.Close()
	s.SetScreens([]receiver.Screen{{ID: "test", Width: 1920, Height: 1080, LogicalWidth: 1920, LogicalHeight: 1080, Hz: 60}}, "test")
	if err := s.Configure(map[string]any{"name": "QuickScreen Refresh Test"}); err != nil {
		t.Fatal(err)
	}
	if err := s.Start(host, 0); err != nil {
		t.Fatal(err)
	}
	initial := s.Status()
	for start := time.Now(); time.Since(start) < time.Second && s.Status().AirReady; {
		time.Sleep(10 * time.Millisecond)
	}
	if s.Status().AirReady {
		t.Fatal("fixture must exit")
	}
	s.Refresh()
	v := s.Status()
	if !v.AirReady || !v.DLNAReady || !v.DirectReady || v.Warning != "" || v.WebPort != initial.WebPort || v.ControlPort != initial.ControlPort {
		t.Fatal("refresh did not restore only AirPlay", v.Warning)
	}
	s.Close()
	s.Refresh()
	if s.Status().Enabled {
		t.Fatal("refresh started a disabled server")
	}
}

func TestAirPlayRejectsHalfOpenControlPipe(t *testing.T) {
	host := os.Getenv("QS_TEST_AIRPLAY_EXIT_HOST")
	if host == "" {
		t.Skip("requires isolated helper")
	}
	s := receiver.New(t.TempDir(), "test")
	defer s.Close()
	s.SetScreens([]receiver.Screen{{ID: "test", Width: 1920, Height: 1080, LogicalWidth: 1920, LogicalHeight: 1080, Hz: 60}}, "test")
	if err := s.Start(host, 0); err != nil {
		t.Fatal(err)
	}
	if v := s.Status(); v.AirReady || !v.DirectReady || !v.DLNAReady || !strings.Contains(v.Warning, "0x00000013") {
		t.Fatalf("advertised before control ready or missing exit status: ready=%v warning=%s", v.AirReady, v.Warning)
	}
	s.Refresh()
	if !s.Status().AirReady {
		t.Fatal("refresh failed")
	}
}

func TestRepeatedAirPlayFailureStopsRetrying(t *testing.T) {
	host := os.Getenv("QS_TEST_AIRPLAY_EXIT_HOST")
	if host == "" {
		t.Skip("requires isolated helper")
	}
	s := receiver.New(t.TempDir(), "test")
	defer s.Close()
	s.SetScreens([]receiver.Screen{{ID: "test", Width: 1920, Height: 1080, LogicalWidth: 1920, LogicalHeight: 1080, Hz: 60}}, "test")
	if err := s.Start(host, 0); err != nil {
		t.Fatal(err)
	}
	initial := s.Status()
	for start := time.Now(); time.Since(start) < 10*time.Second; {
		v := s.Tick()
		if v.AirReady || !v.DirectReady || !v.DLNAReady || v.ControlPort != initial.ControlPort {
			t.Fatal("failed helper affected other services or appeared ready")
		}
		if strings.Contains(v.Warning, "刷新状态") {
			if time.Since(start) < 7*time.Second || !strings.Contains(v.Warning, "0x00000013") {
				t.Fatalf("unexpected retry schedule or exit code: %s", v.Warning)
			}
			s.Refresh()
			if !strings.Contains(s.Status().Warning, "1/3") {
				t.Fatal("manual refresh did not reset retries")
			}
			s.Close()
			time.Sleep(1100 * time.Millisecond)
			if v := s.Tick(); v.Enabled || v.AirReady || v.DirectReady || v.DLNAReady {
				t.Fatal("retry resurrected disabled receiver")
			}
			return
		}
		time.Sleep(25 * time.Millisecond)
	}
	t.Fatal("retry limit was never reached")
}
