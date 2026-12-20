package qsengine_test

import (
	"context"
	"encoding/json"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"testing"
	"time"

	"quickscreen/internal/qsengine"
)

type diagnosticReport struct {
	Summary   string `json:"summary"`
	Reachable bool   `json:"reachable"`
	LocalOnly bool   `json:"local_only"`
	CanTest   bool   `json:"can_test"`
}

func runDiagnostic(t *testing.T, eng qsengine.Engine, request map[string]any) diagnosticReport {
	t.Helper()
	payload, err := json.Marshal(request)
	if err != nil {
		t.Fatal(err)
	}
	raw, err := eng.Quality(string(payload))
	if err != nil {
		t.Fatal(err)
	}
	var report diagnosticReport
	if err := json.Unmarshal([]byte(raw), &report); err != nil {
		t.Fatal(err)
	}
	return report
}

func TestNativeOldTargetAndLocalAdministration(t *testing.T) {
	eng, err := qsengine.NewEngine()
	if err != nil {
		t.Fatal(err)
	}
	if _, err := eng.Start("test", true); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		if err := eng.Shutdown(context.Background()); err != nil {
			t.Error(err)
		}
	})
	if runDiagnostic(t, eng, map[string]any{"action": "status"}).Summary != "已关闭" {
		t.Fatal("server active on startup")
	}
	settings := runDiagnostic(t, eng, map[string]any{"action": "settings"})
	u, err := url.Parse(settings.Summary)
	if err != nil || u.Hostname() != "127.0.0.1" || u.Fragment == "" {
		t.Fatal("expected loopback-only browser authorization")
	}
	client := &http.Client{Timeout: 3 * time.Second, Transport: &http.Transport{}}
	for _, authorized := range []bool{false, true} {
		req, err := http.NewRequest(http.MethodPost, "http://"+u.Host+"/status", nil)
		if err != nil {
			t.Fatal(err)
		}
		req.Header.Set("Origin", "http://"+u.Host)
		want := http.StatusForbidden
		if authorized {
			want = http.StatusOK
			req.Header.Set("Authorization", "Bearer "+u.Fragment)
		}
		resp, err := client.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		resp.Body.Close()
		if resp.StatusCode != want {
			t.Fatalf("settings authorization got %d, want %d", resp.StatusCode, want)
		}
	}
	if runDiagnostic(t, eng, map[string]any{"action": "status"}).Summary != "已关闭" {
		t.Fatal("opening settings enabled server")
	}
	runDiagnostic(t, eng, map[string]any{"action": "stop"})

	tlsServer := httptest.NewTLSServer(http.NotFoundHandler())
	defer tlsServer.Close()
	web := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { _, _ = w.Write([]byte("{}")) }))
	defer web.Close()
	raw, err := eng.ResolveTarget(context.Background(), tlsServer.Listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	var snap struct {
		ID      string `json:"selectedDeviceId"`
		Session struct {
			Kind string `json:"kind"`
		} `json:"sessionState"`
	}
	if err := json.Unmarshal([]byte(raw), &snap); err != nil || snap.Session.Kind != "idle" || snap.ID == "" {
		t.Fatal("resolve failed or started a cast")
	}
	addr := tlsServer.Listener.Addr().(*net.TCPAddr)
	report := runDiagnostic(t, eng, map[string]any{"action": "quick", "run_id": 123, "device_id": snap.ID,
		"port": addr.Port, "host": addr.IP.String(), "web_port": web.Listener.Addr().(*net.TCPAddr).Port})
	if !report.Reachable || !report.LocalOnly || !report.CanTest {
		t.Fatalf("old target report = %+v", report)
	}
}
