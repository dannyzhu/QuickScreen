package dlna_test

import (
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func TestGENASubscribeNotifyRenewCancel(t *testing.T) {
	_, base := start(t, nil)
	notify := make(chan string, 3)
	target := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != "NOTIFY" || r.Header.Get("Seq") != "0" {
			w.WriteHeader(400)
			return
		}
		data, _ := io.ReadAll(r.Body)
		notify <- r.Header.Get("SID") + string(data)
	}))
	defer target.Close()
	subscribe := func(method, callback, id string, status int) string {
		t.Helper()
		req, _ := http.NewRequest(method, base+"/event/avtransport", nil)
		if callback != "" {
			req.Header.Set("CALLBACK", "<"+callback+">")
			req.Header.Set("NT", "upnp:event")
		}
		if id != "" {
			req.Header.Set("SID", id)
		}
		resp, e := client.Do(req)
		if e != nil {
			t.Fatal(e)
		}
		resp.Body.Close()
		if resp.StatusCode != status {
			t.Fatalf("status %d wanted %d", resp.StatusCode, status)
		}
		return resp.Header.Get("SID")
	}
	subscribe("SUBSCRIBE", "http://192.168.1.1:8080/", "", 412)
	id := subscribe("SUBSCRIBE", target.URL, "", 200)
	if !strings.HasPrefix(id, "uuid:") {
		t.Fatal(id)
	}
	select {
	case msg := <-notify:
		if !strings.HasPrefix(msg, id) || !strings.Contains(msg, "STOPPED") {
			t.Fatal(msg)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("missing NOTIFY")
	}
	subscribe("SUBSCRIBE", "", id, 200)
	subscribe("UNSUBSCRIBE", "", id, 200)
	subscribe("SUBSCRIBE", "", id, 412)
}
