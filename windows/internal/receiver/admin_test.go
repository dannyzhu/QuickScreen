package receiver_test

import (
	"encoding/json"
	"io"
	"net/http"
	"net/url"
	"quickscreen/internal/receiver"
	"strings"
	"testing"
)

func request(t *testing.T, address, method, path, body string, auth bool) (int, string) {
	t.Helper()
	u, _ := url.Parse(address)
	req, _ := http.NewRequest(method, "http://"+u.Host+path, strings.NewReader(body))
	if auth {
		req.Header.Set("Authorization", "Bearer "+u.Fragment)
	}
	r, e := http.DefaultClient.Do(req)
	if e != nil {
		t.Fatal(e)
	}
	defer r.Body.Close()
	data, _ := io.ReadAll(r.Body)
	return r.StatusCode, string(data)
}
func TestLocalAdminRequiresFreshAuthorizationAndKeepsSecretsWriteOnly(t *testing.T) {
	s := receiver.New(t.TempDir(), "test")
	defer s.Close()
	a, e := s.SettingsURL()
	if e != nil {
		t.Fatal(e)
	}
	if !strings.HasPrefix(a, "http://127.0.0.1:") {
		t.Fatal("not local")
	}
	if n, html := request(t, a, "GET", "/", "", false); n != 200 || !strings.Contains(html, "panelWidthPct") || !strings.Contains(html, "QuickScreen Windows") || strings.Contains(html, "\\#(") {
		t.Fatal("missing settings UI")
	}
	if n, _ := request(t, a, "POST", "/api/v1/status", "{}", false); n != 403 {
		t.Fatal(n)
	}
	if n, v := request(t, a, "POST", "/api/v1/config", `{"pin":"8216","wifiPassword":"sensitive","template":"meeting"}`, true); n != 200 || strings.Contains(v, "8216") || strings.Contains(v, "sensitive") || !strings.Contains(v, `"requiresPin":true`) || s.Status().Enabled || s.Status().Template != "meeting" {
		t.Fatal(n)
	}
	b, e := s.SettingsURL()
	if e != nil || a == b {
		t.Fatal("fresh authorization")
	}
	if n, _ := request(t, a, "POST", "/api/v1/status", "{}", true); n != 403 {
		t.Fatal(n)
	}
	if n, _ := request(t, b, "POST", "/api/v1/config", `{"showStandby":true,"airPlay":false}`, true); n != 400 || !s.Status().AirPlay {
		t.Fatal(n)
	}
}
func TestStandbyEditKeepsLocalMode(t *testing.T) {
	s := receiver.New(t.TempDir(), "test")
	defer s.Close()
	if err := s.Configure(map[string]any{"displayMode": "fullscreen"}); err != nil {
		t.Fatal(err)
	}
	s.SetMode("pip")
	a, err := s.SettingsURL()
	if err != nil {
		t.Fatal(err)
	}
	// The shared settings page repeats the saved mode for legacy receivers.
	for _, body := range []string{`{"presentation":"standby","displayMode":"fullscreen"}`, `{"presentation":"fullscreen","displayMode":"fullscreen"}`} {
		if n, _ := request(t, a, "POST", "/api/v1/config", body, true); n != 200 || s.Status().Mode != "pip" {
			t.Fatalf("standby edit changed the local selection: status=%d mode=%s", n, s.Status().Mode)
		}
	}
	if s.Status().Presentation != "silent" {
		t.Fatal("expected silent standby")
	}
}

func TestGalleryAcceptsOnlyValidatedMediaAndKeepsOrder(t *testing.T) {
	s := receiver.New(t.TempDir(), "test")
	defer s.Close()
	a, _ := s.SettingsURL()
	base := "/api/v1/media/"
	if code, _ := request(t, a, "POST", base+"wallpapers", "corrupt", true); code != 400 {
		t.Fatal(code)
	}
	_, img := request(t, a, "GET", base+"thumbnail/alpine.jpg", "", true)
	var ids []string
	for i := 0; i < 2; i++ {
		code, data := request(t, a, "POST", base+"wallpapers", img, true)
		var v struct{ WallpaperIDs []string }
		if code != 200 || json.Unmarshal([]byte(data), &v) != nil || len(v.WallpaperIDs) != i+1 {
			t.Fatal(code)
		}
		ids = v.WallpaperIDs
	}
	for _, list := range [][]string{{ids[1], ids[0]}, {ids[0], ids[0]}} {
		raw, _ := json.Marshal(map[string]any{"ids": list})
		code, _ := request(t, a, "POST", base+"wallpapers/order", string(raw), true)
		if (code == 200) != (list[0] != list[1]) {
			t.Fatal(code)
		}
	}
	if code, _ := request(t, a, "DELETE", base+"wallpapers/"+ids[1], "", true); code != 200 {
		t.Fatal(code)
	}
	if code, _ := request(t, a, "GET", base+"thumbnail/"+ids[1], "", true); code != 404 {
		t.Fatal(code)
	}
}

func TestWindowsSettingsExplainCodecRequirements(t *testing.T) {
	s := receiver.New(t.TempDir(), "test")
	defer s.Close()
	a, _ := s.SettingsURL()
	_, html := request(t, a, "GET", "/", "", false)
	if !strings.Contains(html, "需系统支持 HEIF") || strings.Contains(html, "macOS · QuickScreen Direct") {
		t.Fatal("missing Windows media requirements")
	}
}

func TestLocalAdminDistinguishesActiveAndPendingPorts(t *testing.T) {
	s := receiver.New(t.TempDir(), "test")
	defer s.Close()
	if err := s.Start("127.0.0.1", 0); err != nil {
		t.Fatal(err)
	}
	current := s.Status()
	a, _ := s.SettingsURL()
	code, response := request(t, a, "POST", "/api/v1/config", `{"controlPort":12991,"webPort":12992}`, true)
	var v struct{ ControlPort, WebPort, ActiveControlPort, ActiveWebPort int }
	if code != 200 || json.Unmarshal([]byte(response), &v) != nil || v.ControlPort != 12991 || v.WebPort != 12992 || v.ActiveControlPort != current.ControlPort || v.ActiveWebPort != current.WebPort {
		t.Fatal(code, v)
	}
}
