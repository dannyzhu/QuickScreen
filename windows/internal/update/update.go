// Package update checks the shared release catalog and stages the native Windows package.
package update

import (
	"crypto/ecdsa"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"time"
)

const feed = "https://github.com/dannyzhu/QuickScreen/releases/latest/download/updates.json"
const publicKey = "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEI8Zzl0fHllkSyr7RBDINKGsNwnuFerGQPptNHfqyijpnld6YaCzVe63eji6GykMBpbSiYC8vYl8MC+bYbnh2+Q=="

var invalid = errors.New("invalid QuickScreen release")

type Package struct {
	Version string
	URL     string
	Size    int64
	SHA256  string
}

func target(arch string, installed bool) string {
	switch arch {
	case "amd64":
		arch = "x64"
	case "arm64":
	default:
		return ""
	}
	if installed {
		return "windows-" + arch + "-setup"
	}
	return "windows-" + arch + "-portable"
}

func parse(data []byte, id, key string) (Package, error) {
	var env struct{ Payload, Signature string }
	var catalog struct {
		Schema   int
		Packages map[string]Package
	}
	if id == "" || json.Unmarshal(data, &env) != nil {
		return Package{}, invalid
	}
	der, err := base64.StdEncoding.DecodeString(key)
	if err != nil {
		return Package{}, err
	}
	signer, err := x509.ParsePKIXPublicKey(der)
	if err != nil {
		return Package{}, err
	}
	pub, ok := signer.(*ecdsa.PublicKey)
	sig, err := base64.StdEncoding.DecodeString(env.Signature)
	digest := sha256.Sum256([]byte(env.Payload))
	if !ok || err != nil || !ecdsa.VerifyASN1(pub, digest[:], sig) {
		return Package{}, invalid
	}
	if json.Unmarshal([]byte(env.Payload), &catalog) != nil || catalog.Schema != 1 {
		return Package{}, invalid
	}
	item := catalog.Packages[id]
	u, err := url.Parse(item.URL)
	ext := ".zip"
	if strings.HasSuffix(id, "-setup") {
		ext = ".exe"
	}
	if err != nil || u.Scheme != "https" || u.Hostname() == "" || !strings.HasSuffix(u.Path, ext) || u.RawQuery != "" || u.Fragment != "" || item.Size < 1 || item.Size > 512<<20 || len(item.SHA256) != 64 {
		return Package{}, invalid
	}
	return item, nil
}

func number(s string) (int64, error) {
	parts := strings.Split(s, ".")
	if len(parts) != 3 {
		return 0, invalid
	}
	var result int64
	for _, part := range parts {
		n, err := strconv.Atoi(part)
		if err != nil || n < 0 || n > 999999 || strconv.Itoa(n) != part {
			return 0, invalid
		}
		result = result*1000000 + int64(n)
	}
	return result, nil
}

func (p Package) newer(current string) (bool, error) {
	a, err := number(p.Version)
	if err != nil {
		return false, err
	}
	b, err := number(current)
	return err == nil && a > b, err
}

func (p Package) verify(r io.Reader) error {
	h := sha256.New()
	n, err := io.Copy(h, io.LimitReader(r, p.Size+1))
	if err != nil || n != p.Size || hex.EncodeToString(h.Sum(nil)) != p.SHA256 {
		return invalid
	}
	return nil
}

func fetch(address string, timeout time.Duration) (io.ReadCloser, error) {
	client := http.Client{Timeout: timeout, CheckRedirect: func(req *http.Request, via []*http.Request) error {
		if req.URL.Scheme != "https" || len(via) > 5 {
			return invalid
		}
		return nil
	}}
	resp, err := client.Get(address)
	if err != nil {
		return nil, err
	}
	if resp.StatusCode != 200 {
		resp.Body.Close()
		return nil, invalid
	}
	return resp.Body, nil
}

func Installed() bool {
	path, err := os.Executable()
	if err != nil {
		return false
	}
	_, err = os.Stat(filepath.Join(filepath.Dir(path), "Uninstall.exe"))
	return err == nil
}

func Check(current string) (*Package, error) {
	r, err := fetch(feed, 20*time.Second)
	if err != nil {
		return nil, err
	}
	defer r.Close()
	data, err := io.ReadAll(io.LimitReader(r, 65537))
	if err != nil || len(data) > 65536 {
		return nil, invalid
	}
	item, err := parse(data, target(runtime.GOARCH, Installed()), publicKey)
	if err != nil {
		return nil, err
	}
	ok, err := item.newer(current)
	if !ok {
		return nil, err
	}
	return &item, nil
}

func (p Package) Download() (string, error) {
	dir, err := os.UserCacheDir()
	if err != nil {
		return "", err
	}
	dir = filepath.Join(dir, "QuickScreen", "updates")
	if err = os.MkdirAll(dir, 0700); err != nil {
		return "", err
	}
	ext := ".zip"
	if strings.HasSuffix(p.URL, ".exe") {
		ext = ".exe"
	}
	path := filepath.Join(dir, "QuickScreen-"+p.SHA256+ext)
	if f, e := os.Open(path); e == nil {
		e = p.verify(f)
		f.Close()
		if e == nil {
			return path, nil
		}
	}
	r, err := fetch(p.URL, 10*time.Minute)
	if err != nil {
		return "", err
	}
	defer r.Close()
	f, err := os.CreateTemp(dir, "download-*.part")
	if err != nil {
		return "", err
	}
	defer os.Remove(f.Name())
	err = p.verify(io.TeeReader(r, f))
	closeErr := f.Close()
	if err != nil || closeErr != nil {
		return "", invalid
	}
	if err = os.Rename(f.Name(), path); err != nil {
		return "", err
	}
	return path, nil
}

type Preferences struct {
	Check, Auto, Pending bool
	Next                 time.Time
}

func (p Preferences) Due(now time.Time, busy bool) bool {
	return p.Check && !busy && (!now.Before(p.Next) || p.Next.Sub(now) > 24*time.Hour)
}

func prefsFile() string {
	dir, err := os.UserConfigDir()
	if err != nil {
		return ""
	}
	return filepath.Join(dir, "QuickScreen", "updates.json")
}
func Load() Preferences {
	var p Preferences
	if data, err := os.ReadFile(prefsFile()); err == nil && json.Unmarshal(data, &p) == nil {
		if p.Pending {
			p.Next = time.Time{}
		}
		return p
	}
	return Preferences{Check: true}
}
func (p Preferences) Save() error {
	path := prefsFile()
	if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
		return err
	}
	data, err := json.Marshal(p)
	if err != nil {
		return err
	}
	return os.WriteFile(path, data, 0600)
}
