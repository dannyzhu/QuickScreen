package receiver

import (
	"crypto/rand"
	_ "embed"
	"encoding/hex"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"sync"
	"time"
)

//go:generate python3 sync_assets.py
//go:embed settings.html
var settingsPage []byte

type localAdmin struct {
	sync.Mutex
	server      *http.Server
	addr, token string
	expires     time.Time
	expiry      *time.Timer
}

func token() string { var id [24]byte; rand.Read(id[:]); return hex.EncodeToString(id[:]) }
func server(handler http.Handler) *http.Server {
	return &http.Server{Handler: handler, ReadHeaderTimeout: 4 * time.Second, ReadTimeout: 30 * time.Second, WriteTimeout: 35 * time.Second, IdleTimeout: 10 * time.Second, MaxHeaderBytes: 16384}
}
func (a *localAdmin) close() {
	a.Lock()
	defer a.Unlock()
	a.reset()
}
func (a *localAdmin) reset() {
	if a.expiry != nil {
		a.expiry.Stop()
	}
	if a.server != nil {
		go a.server.Close()
		a.server = nil
	}
	a.token = ""
}
func (s *Service) SettingsURL() (string, error) {
	a := &s.admin
	a.Lock()
	defer a.Unlock()
	if a.server == nil {
		ln, e := net.Listen("tcp4", "127.0.0.1:0")
		if e != nil {
			return "", e
		}
		a.addr = ln.Addr().String()
		a.server = server(http.HandlerFunc(s.adminRequest))
		go a.server.Serve(ln)
	}
	if a.expiry != nil {
		a.expiry.Stop()
	}
	id := token()
	a.token = id
	a.expires = time.Now().Add(10 * time.Minute)
	a.expiry = time.AfterFunc(10*time.Minute, func() {
		a.Lock()
		defer a.Unlock()
		if a.token == id {
			a.reset()
		}
	})
	return "http://" + a.addr + "/#" + id, nil
}
func headers(w http.ResponseWriter) {
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("Referrer-Policy", "no-referrer")
	w.Header().Set("X-Frame-Options", "DENY")
	w.Header().Set("Content-Security-Policy", "default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; connect-src 'self'; img-src 'self' data: blob:; base-uri 'none'; frame-ancestors 'none'; form-action 'none'")
}
func jsonReply(w http.ResponseWriter, v any) {
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(v)
}
func (s *Service) adminRequest(w http.ResponseWriter, r *http.Request) {
	headers(w)
	a := &s.admin
	a.Lock()
	origin := r.Header.Get("Origin")
	valid := a.server != nil && r.Host == a.addr && (origin == "" || origin == "http://"+a.addr) && time.Now().Before(a.expires)
	auth := valid && a.token != "" && r.Header.Get("Authorization") == "Bearer "+a.token
	a.Unlock()
	if valid && r.Method == "GET" && r.URL.Path == "/" {
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		w.Write(settingsPage)
		return
	}
	if !auth {
		w.WriteHeader(403)
		return
	}
	switch r.Method + " " + r.URL.Path {
	case "GET /api/v1/media/qr":
		if b := QR(s.Status().GuideURL); b != nil {
			w.Header().Set("Content-Type", "image/png")
			w.Write(b)
		} else {
			w.WriteHeader(404)
		}
		return
	case "POST /api/v1/status":
	case "POST /api/v1/config":
		var patch map[string]any
		body, e := io.ReadAll(http.MaxBytesReader(w, r.Body, 32768))
		if e != nil || json.Unmarshal(body, &patch) != nil || patch == nil || s.Configure(patch) != nil {
			w.WriteHeader(400)
			return
		}
	case "POST /api/v1/stop":
		jsonReply(w, struct{}{})
		w.(http.Flusher).Flush()
		s.Close()
		return
	default:
		if s.mediaRequest(w, r) {
			return
		}
	}
	s.mu.Lock()
	v := s.snapshot()
	cfg := v.Settings
	cfg.ControlPort, cfg.WebPort = s.cfg.ControlPort, s.cfg.WebPort
	hasPIN := s.cfg.Pin != ""
	s.mu.Unlock()
	data, _ := json.Marshal(cfg)
	var d map[string]any
	json.Unmarshal(data, &d)
	delete(d, "wifiPassword")
	delete(d, "pin")
	d["hasWifiPassword"] = v.HasWifiPassword
	d["enabled"], d["busy"], d["requiresPin"] = v.Enabled, v.Busy, hasPIN
	d["quickCode"] = v.Code
	d["guideURL"] = v.GuideURL
	if v.Enabled {
		d["activeControlPort"], d["activeWebPort"] = v.ControlPort, v.WebPort
	}
	screens := []map[string]string{}
	for i, screen := range v.Screens {
		screens = append(screens, map[string]string{"id": screen.ID, "label": v.ScreenLabel(i)})
	}
	d["localScreens"] = screens
	d["wallpaperIDs"] = v.Wallpapers
	d["logoID"] = v.LogoID
	d["stockIDs"] = builtin
	jsonReply(w, d)
}
