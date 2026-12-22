// Package remote provides a separate short-lived playback-only HTTP listener.
// The owner closes this server when the session, media or interface changes.
package remote

import (
	"context"
	"crypto/rand"
	"crypto/subtle"
	_ "embed"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"sync"
	"time"
)

//go:embed remote.html
var page string

type Status struct {
	Media     bool     `json:"media"`
	Playing   bool     `json:"playing"`
	Muted     bool     `json:"muted"`
	Aspect    string   `json:"aspect"`
	Volume    float64  `json:"volume"`
	Position  float64  `json:"position"`
	Duration  float64  `json:"duration"`
	Rate      float64  `json:"rate"`
	Subtitles []string `json:"subtitles"`
	Subtitle  int      `json:"subtitle"`
	Heights   []int    `json:"heights"`
	Height    int      `json:"height"`
}
type Server struct {
	window              time.Time
	count               int
	listen              net.Listener
	http                *http.Server
	handle              func(string, string) (Status, error)
	mu                  sync.Mutex
	ticket, grant, peer string
	deadline            time.Time
	timeout             *time.Timer
}

func secret() string {
	var key [32]byte
	rand.Read(key[:])
	return hex.EncodeToString(key[:])
}
func local(ip net.IP) bool {
	return ip.To4() != nil && (ip.IsPrivate() || ip.IsLoopback() || ip.IsLinkLocalUnicast())
}
func Start(host string, handle func(action, value string) (Status, error)) (*Server, error) {
	if handle == nil || !local(net.ParseIP(host)) {
		return nil, errors.New("invalid playback remote address")
	}
	ln, err := net.Listen("tcp4", host+":0")
	if err != nil {
		return nil, err
	}
	s := &Server{listen: ln, handle: handle, ticket: secret()}
	s.http = &http.Server{Handler: s, ReadTimeout: 4 * time.Second, WriteTimeout: 5 * time.Second, IdleTimeout: 5 * time.Second, MaxHeaderBytes: 8192}
	s.deadline = time.Now().Add(90 * time.Second)
	s.timeout = time.AfterFunc(90*time.Second, func() { s.close(true) })
	go s.http.Serve(ln)
	return s, nil
}
func (s *Server) URL() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.ticket == "" || !time.Now().Before(s.deadline) {
		return ""
	}
	return "http://" + s.listen.Addr().String() + "/#" + s.ticket
}
func (s *Server) Active() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return time.Now().Before(s.deadline)
}
func (s *Server) Close() { s.close(false) }
func (s *Server) close(expire bool) {
	s.mu.Lock()
	if s.deadline.IsZero() || expire && time.Now().Before(s.deadline) {
		s.mu.Unlock()
		return
	}
	s.ticket, s.grant, s.peer = "", "", ""
	s.deadline = time.Time{}
	s.timeout.Stop()
	s.mu.Unlock()
	s.listen.Close()
	// Calling Close from the end command must still allow its response to flush.
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), time.Second)
		defer cancel()
		if s.http.Shutdown(ctx) != nil {
			s.http.Close()
		}
	}()
}
func (s *Server) claim(peer, ticket string) string {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.ticket == "" || !time.Now().Before(s.deadline) || subtle.ConstantTimeCompare([]byte(ticket), []byte(s.ticket)) != 1 {
		return ""
	}
	s.ticket = ""
	s.grant = secret()
	s.peer = peer
	s.deadline = time.Now().Add(30 * time.Minute)
	s.timeout.Reset(30 * time.Minute)
	return s.grant
}
func (s *Server) authorized(peer, authorization string) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.peer == peer && s.grant != "" && time.Now().Before(s.deadline) && subtle.ConstantTimeCompare([]byte(authorization), []byte("Bearer "+s.grant)) == 1
}
func writeStatus(w http.ResponseWriter, v Status, err error) {
	if err != nil {
		w.WriteHeader(409)
		return
	}
	if v.Subtitles == nil {
		v.Subtitles = []string{}
	}
	if v.Heights == nil {
		v.Heights = []int{}
	}
	json.NewEncoder(w).Encode(v)
}

const api = "/api/v1/remote/"

func (s *Server) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Referrer-Policy", "no-referrer")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("Content-Security-Policy", "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'")
	peer, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil || !local(net.ParseIP(peer)) || r.Host != s.listen.Addr().String() {
		w.WriteHeader(403)
		return
	}
	if !s.Active() {
		w.WriteHeader(410)
		return
	}
	if r.Method == "GET" && r.RequestURI == "/" {
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		io.WriteString(w, page)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	var args map[string]string
	if r.Method == "POST" {
		if len(r.Header.Values("Origin")) != 1 || r.Header.Get("Origin") != "http://"+r.Host || r.Header.Get("Content-Type") != "application/json" {
			w.WriteHeader(403)
			return
		}
		if r.ContentLength < 0 || r.ContentLength > 512 {
			w.WriteHeader(413)
			return
		}
		body, e := io.ReadAll(io.LimitReader(r.Body, 513))
		if e != nil || json.Unmarshal(body, &args) != nil {
			w.WriteHeader(400)
			return
		}
		if r.RequestURI == api+"claim" {
			if len(args) == 1 {
				if token := s.claim(peer, args["ticket"]); token != "" {
					json.NewEncoder(w).Encode(map[string]string{"token": token})
					return
				}
			}
			w.WriteHeader(401)
			return
		}
	}
	if !s.authorized(peer, r.Header.Get("Authorization")) {
		w.WriteHeader(401)
		return
	}
	if r.Method == "GET" && r.RequestURI == api+"state" {
		v, e := s.handle("status", "")
		writeStatus(w, v, e)
		return
	}
	if r.Method == "POST" && r.RequestURI == api+"command" {
		s.command(w, args)
		return
	}
	w.WriteHeader(404)
}
