package airplay_test

import (
	"bytes"
	"encoding/base64"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"quickscreen/internal/airplay"
	"testing"
	"time"
)

func TestPackagedReceiverStartsControlsPlaybackAndCloses(t *testing.T) {
	host := os.Getenv("QS_AIRPLAY_TEST_HOST")
	if host == "" {
		t.Skip("Set QS_AIRPLAY_TEST_HOST on a test LAN and run beside the bundled helper.")
	}
	events := make(chan airplay.Event, 16)
	r, err := airplay.Start("QuickScreen 合成测试", "stable-test", host, func(e airplay.Event) { events <- e })
	if err != nil {
		t.Fatal(err)
	}
	defer r.Stop()
	u := fmt.Sprintf("http://localhost:%d/master.m3u8", r.Port())
	if !r.LocalPlaylist(u) || r.LocalPlaylist(u+"?test") || r.LocalPlaylist("http://localhost:80/master.m3u8") {
		t.Fatal("playlist not scoped")
	}
	// Binary plist, uuid and Content-Location only. No external fetch.
	play, _ := base64.StdEncoding.DecodeString("YnBsaXN0MDDSAQIDBF8QEENvbnRlbnQtTG9jYXRpb25UdXVpZF8QIGh0dHBzOi8vZXhhbXBsZS5pbnZhbGlkL3Rlc3QubXA0XxAkYmI2YjgzNzUtODFjMC00NTgxLWE3YTItN2M3OWM2YjQxMTM0CA0gJUgAAAAAAAABAQAAAAAAAAAFAAAAAAAAAAAAAAAAAAAAbw==")
	client := http.Client{Timeout: 2 * time.Second}
	for _, v := range []struct {
		path, kind string
		body       []byte
		value      float64
	}{{"play", "url", play, 0}, {"rate?value=0", "rate", nil, 0}, {"scrub?position=8.5", "seek", nil, 8.5}, {"stop", "end", nil, 0}} {
		req, err := http.NewRequest("POST", fmt.Sprintf("http://127.0.0.1:%d/%s", r.Port(), v.path), bytes.NewReader(v.body))
		if err != nil {
			t.Fatal(err)
		}
		req.Close = true
		req.Host = "localhost"
		req.Header.Set("Content-Type", "application/x-apple-binary-plist")
		req.Header["X-Apple-Session-ID"] = []string{"396279FA-5961-4F6C-ADCE-86E6E62FF06E"}
		resp, err := client.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		io.Copy(io.Discard, resp.Body)
		resp.Body.Close()
		if resp.StatusCode != 200 {
			t.Fatal(v.path, resp.Status)
		}
		select {
		case e := <-events:
			if e.Kind != v.kind || e.Value != v.value || (v.kind == "url" && e.URL != "https://example.invalid/test.mp4") {
				t.Fatalf("%s: unexpected event %+v", v.path, e)
			}
		case <-time.After(time.Second):
			t.Fatal("missing " + v.kind)
		}
		r.Update(0, 10, 1, true, false)
	}
	r.Stop()
	if r.LocalPlaylist(u) || r.Port() != 0 {
		t.Fatal("stale session")
	}
}

func TestImmediateRestart(t *testing.T) {
	host := os.Getenv("QS_AIRPLAY_TEST_HOST")
	if host == "" {
		t.Skip("requires an isolated test interface")
	}
	for i := 0; i < 4; i++ {
		r, e := airplay.Start("QuickScreen Helper Test", "test", host, func(airplay.Event) {})
		if e != nil {
			t.Fatal(e)
		}
		p := r.Port()
		r.Stop()
		deadline := time.Now().Add(2 * time.Second)
		for {
			conn, e := net.DialTimeout("tcp", fmt.Sprintf("127.0.0.1:%d", p), time.Millisecond*50)
			if e != nil {
				break
			}
			conn.Close()
			if time.Now().After(deadline) {
				t.Fatal("listener not released")
			}
			time.Sleep(time.Millisecond * 20)
		}
	}
}
