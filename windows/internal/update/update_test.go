package update

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"
)

func TestSignedCatalog(t *testing.T) {
	data, err := os.ReadFile("../../../scripts/fixtures/update-test.json")
	if err != nil {
		t.Fatal(err)
	}
	var f struct{ PublicKey string }
	if err = json.Unmarshal(data, &f); err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		arch      string
		installed bool
		version   string
	}{
		{"amd64", true, "1.1.80"}, {"arm64", false, "1.1.79"}, {"amd64", false, "1.1.80"}, {"arm64", true, "1.1.79"},
	} {
		id := target(tc.arch, tc.installed)
		p, err := parse(data, id, f.PublicKey)
		if err != nil || p.Version != tc.version {
			t.Fatal(id, p, err)
		}
		if _, err = parse(data, id, publicKey); err == nil {
			t.Fatal("untrusted key")
		}
		if _, err = parse(bytes.ReplaceAll(data, []byte(tc.version), []byte("1.1.99")), id, f.PublicKey); err == nil {
			t.Fatal("tamper")
		}
		for _, s := range []string{"abc", "abcd", "abd", "a"} {
			if (p.verify(bytes.NewBufferString(s)) == nil) != (s == "abc") {
				t.Fatal(s)
			}
		}
		for _, current := range []string{"1.1.9", tc.version, "1.10.0", "1.1.9-alpha"} {
			newer, err := p.newer(current)
			if newer != (current == "1.1.9") || (err != nil) != (current == "1.1.9-alpha") {
				t.Fatal(current, newer, err)
			}
		}
	}
	if _, err = parse(data, target("386", false), f.PublicKey); err == nil {
		t.Fatal("invalid architecture")
	}
}

func TestAutomaticPolicy(t *testing.T) {
	now := time.Now()
	p := Preferences{Check: true}
	if !p.Due(now, false) || p.Due(now, true) {
		t.Fatal("idle only")
	}
	p.Next = now.Add(time.Hour)
	if p.Due(now, false) {
		t.Fatal("too soon")
	}
	p.Check = false
	if p.Due(now.Add(time.Hour*2), false) {
		t.Fatal("disabled")
	}
}

func TestReleaseDirectory(t *testing.T) {
	root := os.Getenv("QS_TEST_UPDATE_DIRECTORY")
	if root == "" {
		t.Skip("set QS_TEST_UPDATE_DIRECTORY to verify release files")
	}
	data, err := os.ReadFile(filepath.Join(root, "updates.json"))
	if err != nil {
		t.Fatal(err)
	}
	for _, id := range []string{"windows-x64-setup", "windows-arm64-setup", "windows-x64-portable", "windows-arm64-portable"} {
		p, err := parse(data, id, publicKey)
		if err != nil {
			t.Fatal(id, err)
		}
		f, err := os.Open(filepath.Join(root, filepath.Base(p.URL)))
		if err != nil {
			t.Fatal(err)
		}
		err = p.verify(f)
		f.Close()
		if err != nil {
			t.Fatal(id, err)
		}
	}
}

func TestDownloadIntegrityAndCache(t *testing.T) {
	cache := t.TempDir()
	switch runtime.GOOS {
	case "darwin":
		t.Setenv("HOME", cache)
	case "windows":
		t.Setenv("LocalAppData", cache)
	default:
		t.Setenv("XDG_CACHE_HOME", cache)
	}
	data, err := os.ReadFile("../../../scripts/fixtures/update-test.json")
	if err != nil {
		t.Fatal(err)
	}
	var f struct{ PublicKey string }
	if err = json.Unmarshal(data, &f); err != nil {
		t.Fatal(err)
	}
	p, err := parse(data, "windows-arm64-portable", f.PublicKey)
	if err != nil {
		t.Fatal(err)
	}
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/ok.zip":
			w.Write([]byte("abc"))
		case "/bad.zip":
			w.Write([]byte("bad"))
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()
	saved := http.DefaultTransport
	http.DefaultTransport = srv.Client().Transport
	defer func() { http.DefaultTransport = saved }()
	for _, file := range []string{"/404.zip", "/bad.zip"} {
		p.URL = srv.URL + file
		if _, err := p.Download(); err == nil {
			t.Fatal(file)
		}
	}
	p.URL = srv.URL + "/ok.zip"
	path, err := p.Download()
	if err != nil || !strings.HasPrefix(path, cache) {
		t.Fatal(path, err)
	}
	p.URL = srv.URL + "/404.zip"
	if _, err := p.Download(); err != nil {
		t.Fatal("valid cache missed")
	}
	if err := os.WriteFile(path, []byte("bad"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := p.Download(); err == nil {
		t.Fatal("corrupt cache accepted")
	}
}
