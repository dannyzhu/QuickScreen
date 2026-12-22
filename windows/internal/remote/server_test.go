package remote_test

import (
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"quickscreen/internal/remote"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

type phone struct {
	t                           *testing.T
	base, origin, token, ticket string
	s                           *remote.Server
}

func (p *phone) send(path, payload string, status int) string {
	p.t.Helper()
	method := "GET"
	if payload != "" {
		method = "POST"
	}
	req, e := http.NewRequest(method, p.base+path, strings.NewReader(payload))
	if e != nil {
		p.t.Fatal(e)
	}
	if p.origin != "" {
		req.Header.Set("Origin", p.origin)
	}
	req.Header.Set("Content-Type", "application/json")
	if p.token != "" {
		req.Header.Set("Authorization", "Bearer "+p.token)
	}
	res, e := (&http.Client{Timeout: time.Second}).Do(req)
	if e != nil {
		p.t.Fatal(e)
	}
	defer res.Body.Close()
	b, _ := io.ReadAll(res.Body)
	if res.StatusCode != status {
		p.t.Fatalf("%s %d wanted %d", path, res.StatusCode, status)
	}
	return string(b)
}
func open(t *testing.T, f func(string, string) (remote.Status, error)) *phone {
	t.Helper()
	s, err := remote.Start("127.0.0.1", f)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(s.Close)
	u, err := url.Parse(s.URL())
	if err != nil || len(u.Fragment) < 32 {
		t.Fatal("missing invitation")
	}
	return &phone{t: t, s: s, base: "http://" + u.Host, origin: "http://" + u.Host, ticket: u.Fragment}
}

const api = "/api/v1/remote/"

func (p *phone) claim() {
	data := p.send(api+"claim", fmt.Sprintf(`{"ticket":%q}`, p.ticket), 200)
	var v struct{ Token string }
	if json.Unmarshal([]byte(data), &v) != nil || len(v.Token) < 32 {
		p.t.Fatal("missing grant")
	}
	p.token = v.Token
}
func TestInvitationClaimAndRevocation(t *testing.T) {
	p := open(t, func(a, v string) (remote.Status, error) { return remote.Status{Media: true, Rate: 1.25}, nil })
	page := p.send("/", "", 200)
	if strings.Contains(page, p.ticket) || !strings.Contains(page, "history.replaceState") {
		t.Fatal("invitation leaked")
	}
	p.send(api+"state", "", 401)
	p.origin = "http://untrusted.invalid"
	body := fmt.Sprintf(`{"ticket":%q}`, p.ticket)
	p.send(api+"claim", body, 403)
	p.origin = p.base
	p.send(api+"claim", `{"ticket":"bad"}`, 401)
	p.claim()
	if p.s.URL() != "" || !p.s.Active() {
		t.Fatal("invitation should be consumed, not revoked")
	}
	p.send(api+"claim", body, 401)
	snapshot := p.send(api+"state", "", 200)
	for _, key := range []string{`"rate":1.25`, `"subtitles":[]`, `"heights":[]`} {
		if !strings.Contains(snapshot, key) {
			t.Fatal(snapshot)
		}
	}
	p.send("/api/v1/config", "", 404)
	p.s.Close()
	if p.s.Active() || p.s.URL() != "" {
		t.Fatal("still active")
	}
}
func TestRemoteOnlyPermitsCurrentSessionActions(t *testing.T) {
	var media atomic.Bool
	sent := make(chan string, 12)
	p := open(t, func(a, v string) (remote.Status, error) {
		if a != "status" {
			sent <- a + " " + v
		}
		return remote.Status{Media: media.Load(), Subtitles: []string{"English"}, Heights: []int{1080}, Duration: 122}, nil
	})
	p.claim()
	send := func(a, v string, code int) {
		p.send(api+"command", fmt.Sprintf(`{"action":%q,"value":%q}`, a, v), code)
	}
	send("pause", "", 409)
	media.Store(true)
	for _, pair := range [][2]string{{"volume", "2"}, {"start", ""}, {"rate", "3"}, {"subtitle", "1"}, {"height", "2160"}, {"seek", "NaN"}, {"seek", "123"}, {"mute", "1"}, {"aspect", "xx"}} {
		send(pair[0], pair[1], 400)
	}
	for _, pair := range [][2]string{{"volume", "0.5"}, {"mute", "true"}, {"aspect", "fill"}, {"rate", "1.75"}, {"height", "1080"}, {"subtitle", "-1"}, {"seek", "8.5"}, {"pause", ""}, {"resume", ""}, {"end", ""}} {
		send(pair[0], pair[1], 200)
		select {
		case got := <-sent:
			if got != pair[0]+" "+pair[1] {
				t.Fatal(got)
			}
		default:
			t.Fatal(pair[0])
		}
	}
	if p.s.Active() {
		t.Fatal("expected end to revoke")
	}
}

func TestCommandsAreRateLimitedAndBounded(t *testing.T) {
	p := open(t, func(a, v string) (remote.Status, error) { return remote.Status{}, nil })
	p.claim()
	p.send(api+"command", strings.Repeat("X", 513), 413)
	p.send(api+"command", `{"action":"volume","value":"0.5","admin":"yes"}`, 400)
	for i := 0; i < 19; i++ {
		p.send(api+"command", `{"action":"mute","value":"false"}`, 200)
	}
	p.send(api+"command", `{"action":"mute","value":"false"}`, 429)
	p.send(api+"state", "", 200)
}

func TestConcurrentClaimAllowsOneController(t *testing.T) {
	p := open(t, func(a, v string) (remote.Status, error) { return remote.Status{}, nil })
	payload := fmt.Sprintf(`{"ticket":%q}`, p.ticket)
	outcomes := make(chan int, 8)
	for i := 0; i < 8; i++ {
		go func() {
			req, _ := http.NewRequest("POST", p.base+api+"claim", strings.NewReader(payload))
			req.Header.Set("Content-Type", "application/json")
			req.Header.Set("Origin", p.origin)
			res, err := (&http.Client{Timeout: 2 * time.Second}).Do(req)
			if err != nil {
				outcomes <- 0
				return
			}
			res.Body.Close()
			outcomes <- res.StatusCode
		}()
	}
	result := map[int]int{}
	for i := 0; i < 8; i++ {
		result[<-outcomes]++
	}
	if result[200] != 1 || result[401] != 7 {
		t.Fatal(result)
	}
}
