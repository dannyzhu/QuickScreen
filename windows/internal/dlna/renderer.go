// Package dlna exposes a LAN-only UPnP renderer. Playback is owned by the
// caller, which also applies protocol arbitration and validates media redirects.
package dlna

import (
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

type Command struct {
	Action, URL, Peer string
	Value             float64
}
type State struct {
	AllowTakeover          bool
	Playing, Paused, Muted bool
	Volume                 int
	Position, Duration     float64
}
type Renderer struct {
	subMu         sync.Mutex
	subs          map[string]*subscription
	owner         atomic.Pointer[string]
	mutating      atomic.Bool
	ssdp          *net.UDPConn
	targets       []string
	udn, location string
	handler       func(Command) (State, error)
	pages         map[string]string
	server        *http.Server
	listener      net.Listener
	ctx           context.Context
	cancel        context.CancelFunc
	once          sync.Once
}

func Start(host, name, id string, handler func(Command) (State, error)) (*Renderer, error) {
	ip := net.ParseIP(host)
	if !local(ip) || strings.TrimSpace(name) == "" || id == "" || handler == nil {
		return nil, errors.New("invalid DLNA configuration")
	}
	var ln net.Listener
	var err error
	for port := 9988; port <= 9999; port++ {
		if port == 9999 {
			ln, err = net.Listen("tcp4", host+":0")
		} else {
			ln, err = net.Listen("tcp4", fmt.Sprintf("%s:%d", host, port))
		}
		if err == nil {
			break
		}
	}
	if err != nil {
		return nil, err
	}
	hash := sha256.Sum256([]byte(id))
	udn := fmt.Sprintf("uuid:%x-%x-%x-%x-%x", hash[:4], hash[4:6], hash[6:8], hash[8:10], hash[10:16])
	ctx, cancel := context.WithCancel(context.Background())
	r := &Renderer{udn: udn, location: "http://" + ln.Addr().String() + "/dlna/device.xml", ctx: ctx, cancel: cancel, listener: ln, pages: describe(name, udn), handler: handler}
	r.server = &http.Server{Handler: r, ReadTimeout: 5 * time.Second, WriteTimeout: 6 * time.Second, MaxHeaderBytes: 16384, BaseContext: func(net.Listener) context.Context { return ctx }}
	r.server.SetKeepAlivesEnabled(false)
	if err = r.discover(ip); err != nil {
		r.Stop()
		return nil, err
	}
	go r.server.Serve(ln)
	return r, nil
}
func (r *Renderer) Location() string { return r.location }
func (r *Renderer) Stop() {
	r.once.Do(func() {
		r.cancel()
		if r.ssdp != nil {
			r.advertise("byebye")
			r.ssdp.Close()
		}
		r.listener.Close()
		r.server.Close()
	})
}
func local(ip net.IP) bool {
	return ip.To4() != nil && (ip.IsPrivate() || ip.IsLoopback() || ip.IsLinkLocalUnicast())
}
func (r *Renderer) ServeHTTP(w http.ResponseWriter, req *http.Request) {
	peer, _, err := net.SplitHostPort(req.RemoteAddr)
	if err != nil || !local(net.ParseIP(peer)) || req.Header.Values("Origin") != nil || len(req.TransferEncoding) > 0 || req.ContentLength > 262144 || r.ctx.Err() != nil {
		w.WriteHeader(403)
		return
	}
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Server", serverID)
	w.Header().Set("Content-Type", "text/xml; charset=utf-8")
	if req.Method == "GET" || req.Method == "HEAD" {
		if body, ok := r.pages[req.URL.Path]; ok {
			w.Header().Set("Content-Length", fmt.Sprint(len(body)))
			if req.Method == "GET" {
				io.WriteString(w, body)
			}
			return
		}
	}
	for _, s := range services {
		if (req.Method == "SUBSCRIBE" || req.Method == "UNSUBSCRIBE") && req.URL.Path == "/dlna/event/"+s.path() {
			r.subscribe(w, req, peer, s)
			return
		}
		if req.Method == "POST" && req.URL.Path == "/dlna/control/"+s.path() {
			r.control(w, req, peer, s)
			return
		}
	}
	w.WriteHeader(404)
}
