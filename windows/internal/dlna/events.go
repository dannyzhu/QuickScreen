package dlna

import (
	"context"
	"crypto/rand"
	"fmt"
	"html"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"
)

type subscription struct {
	peer, service string
	expiry        time.Time
	cancel        context.CancelFunc
}

func callback(raw, peer string) string {
	if len(raw) < 3 || raw[0] != '<' || raw[len(raw)-1] != '>' {
		return ""
	}
	u, err := url.Parse(raw[1 : len(raw)-1])
	if err != nil || u.Scheme != "http" || u.User != nil || u.Hostname() != peer || u.Fragment != "" {
		return ""
	}
	port, err := strconv.ParseUint(u.Port(), 10, 16)
	if err != nil || port < 1024 {
		return ""
	}
	return u.String()
}
func (r *Renderer) subscribe(w http.ResponseWriter, req *http.Request, peer string, s service) {
	fail := func() { w.WriteHeader(412) }
	timeout := 1800
	if suffix, ok := strings.CutPrefix(req.Header.Get("Timeout"), "Second-"); ok {
		if n, err := strconv.Atoi(suffix); err == nil {
			timeout = min(7200, max(60, n))
		}
	}
	id := req.Header.Get("Sid")
	now := time.Now()
	expiry := now.Add(time.Second * time.Duration(timeout))
	r.subMu.Lock()
	defer r.subMu.Unlock()
	if r.ctx.Err() != nil {
		fail()
		return
	}
	if id != "" {
		sub := r.subs[id]
		if sub == nil || sub.peer != peer || sub.service != s.name || !now.Before(sub.expiry) || req.Header.Values("Callback") != nil || req.Header.Values("Nt") != nil {
			fail()
			return
		}
		if req.Method == "UNSUBSCRIBE" {
			sub.cancel()
			delete(r.subs, id)
			return
		}
		sub.expiry = expiry
	} else {
		raw := callback(req.Header.Get("Callback"), peer)
		if raw == "" || req.Method != "SUBSCRIBE" || req.Header.Get("Nt") != "upnp:event" || len(r.subs) >= 24 {
			fail()
			return
		}
		n := 0
		for _, sub := range r.subs {
			if sub.peer == peer {
				n++
			}
		}
		if n >= 6 {
			fail()
			return
		}
		var key [16]byte
		rand.Read(key[:])
		id = fmt.Sprintf("uuid:%x-%x-%x-%x-%x", key[:4], key[4:6], key[6:8], key[8:10], key[10:])
		ctx, cancel := context.WithCancel(r.ctx)
		sub := &subscription{peer: peer, service: s.name, expiry: expiry, cancel: cancel}
		if r.subs == nil {
			r.subs = map[string]*subscription{}
		}
		r.subs[id] = sub
		go r.notify(ctx, id, raw, sub)
	}
	w.Header().Set("SID", id)
	w.Header().Set("TIMEOUT", fmt.Sprintf("Second-%d", timeout))
}
func (r *Renderer) change(sub *subscription) (string, error) {
	if sub.service == "ConnectionManager" {
		return "<SinkProtocolInfo>" + protocols + "</SinkProtocolInfo>", nil
	}
	state, err := r.handler(Command{Action: "status", Peer: sub.peer})
	if err != nil {
		return "", err
	}
	name := "AVT"
	detail := `<TransportState val="` + transport(r.active(sub.peer, state), state) + `"/><TransportStatus val="OK"/>`
	if sub.service == "RenderingControl" {
		name = "RCS"
		detail = fmt.Sprintf(`<Volume channel="Master" val="%d"/><Mute channel="Master" val="%s"/>`, state.Volume, boolStr(state.Muted))
	}
	event := `<Event xmlns="urn:schemas-upnp-org:metadata-1-0/` + name + `/"><InstanceID val="0">` + detail + `</InstanceID></Event>`
	return "<LastChange>" + html.EscapeString(event) + "</LastChange>", nil
}
func (r *Renderer) notify(ctx context.Context, id, raw string, sub *subscription) {
	defer sub.cancel()
	// Only the literal subscribing peer on an unprivileged port. Avoid proxy and redirect delegation.
	client := http.Client{Timeout: 2 * time.Second, Transport: &http.Transport{DisableKeepAlives: true}, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	timer := time.NewTimer(60 * time.Millisecond)
	defer timer.Stop()
	last := ""
	var seq uint32
	for {
		select {
		case <-ctx.Done():
			return
		case <-timer.C:
		}
		r.subMu.Lock()
		expired := time.Now().After(sub.expiry)
		if expired {
			delete(r.subs, id)
		}
		r.subMu.Unlock()
		if expired || ctx.Err() != nil {
			return
		}
		timer.Reset(500 * time.Millisecond)
		detail, err := r.change(sub)
		if err != nil || detail == last {
			continue
		}
		payload := xmlDecl + `<e:propertyset xmlns:e="urn:schemas-upnp-org:event-1-0"><e:property>` + detail + "</e:property></e:propertyset>"
		req, e := http.NewRequestWithContext(ctx, "NOTIFY", raw, strings.NewReader(payload))
		if e != nil {
			continue
		}
		req.Header.Set("SID", id)
		req.Header.Set("SEQ", fmt.Sprint(seq))
		req.Header.Set("NT", "upnp:event")
		req.Header.Set("NTS", "upnp:propchange")
		req.Header.Set("Content-Type", "text/xml; charset=utf-8")
		if res, e := client.Do(req); e == nil {
			res.Body.Close()
		}
		last = detail
		seq++
		if seq == 0 {
			seq = 1
		}
	}
}
