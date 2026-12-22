package dlna_test

import (
	"io"
	"net/http"
	"quickscreen/internal/dlna"
	"strings"
	"testing"
	"time"
)

var client = http.Client{Timeout: 2 * time.Second}

func start(t *testing.T, f func(dlna.Command) (dlna.State, error)) (*dlna.Renderer, string) {
	t.Helper()
	if f == nil {
		f = func(dlna.Command) (dlna.State, error) { return dlna.State{}, nil }
	}
	r, e := dlna.Start("127.0.0.1", "TV & 投屏", "test", f)
	if e != nil {
		t.Fatal(e)
	}
	t.Cleanup(r.Stop)
	return r, strings.TrimSuffix(r.Location(), "/device.xml")
}
func TestDescriptionAndShutdown(t *testing.T) {
	r, base := start(t, nil)
	for path, want := range map[string]string{"/device.xml": "TV &amp; 投屏", "/scpd/avtransport.xml": "SetAVTransportURI", "/scpd/renderingcontrol.xml": "GetVolume", "/scpd/connectionmanager.xml": "GetProtocolInfo"} {
		res, e := client.Get(base + path)
		if e != nil {
			t.Fatal(e)
		}
		body, _ := io.ReadAll(res.Body)
		res.Body.Close()
		if res.StatusCode != 200 || !strings.Contains(string(body), want) {
			t.Fatal(path)
		}
	}
	r.Stop()
	if res, err := client.Get(base + "/device.xml"); err == nil {
		res.Body.Close()
		t.Fatal("still serving")
	}
}

func TestOneHundredImmediateRestarts(t *testing.T) {
	for i := 0; i < 100; i++ {
		r, _ := start(t, nil)
		r.Stop()
	}
}
