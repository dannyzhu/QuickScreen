// Package direct adapts QuickScreen Core's shared receiver C ABI to Go.
// The session, TLS, Opus playout and packet recovery all run inside Qsengine.
package direct

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
)

type Config struct {
	IP, Directory, PIN, Codecs string
	TCPPort, UDPPort           uint16
	FirstLocked                bool
}

type Receiver struct {
	TCPPort, UDPPort uint16
	Fingerprint      string
	api              *nativeAPI
	handle           atomic.Uintptr
}

func asFlag(value bool) uint8 {
	if value {
		return 1
	}
	return 0
}

func optional(value string) *byte {
	if value == "" {
		return nil
	}
	return &append([]byte(value), 0)[0]
}

func status(rc int32) error {
	if rc != 0 {
		return fmt.Errorf("QuickScreen Direct 操作失败 (%d)", rc)
	}
	return nil
}

var errInput = errors.New("无效的 QuickScreen 接收参数")

func Start(c Config) (*Receiver, error) {
	if !filepath.IsAbs(c.Directory) || strings.ContainsRune(c.PIN, 0) || strings.ContainsRune(c.IP, 0) || strings.ContainsRune(c.Codecs, 0) {
		return nil, errInput
	}
	a, err := loadAPI()
	if err != nil {
		return nil, err
	}
	dir := filepath.Join(c.Directory, "direct-tls")
	if err := os.MkdirAll(dir, 0700); err != nil {
		return nil, err
	}
	r := &Receiver{api: a}
	h := a.start(c.IP, c.TCPPort, c.UDPPort, optional(c.PIN), asFlag(c.FirstLocked),
		filepath.Join(dir, "cert.pem"), filepath.Join(dir, "key.pem"), &r.TCPPort, &r.UDPPort)
	if h == 0 {
		return nil, errors.New("无法启动 QuickScreen Direct，请检查端口、PIN 和证书目录")
	}
	r.handle.Store(h)
	var buf [65]byte
	if a.cert(h, &buf[0], uintptr(len(buf))) != 0 || len(cText(buf[:])) != 64 {
		r.Close()
		return nil, errors.New("无法读取 QuickScreen Direct 证书指纹")
	}
	r.Fingerprint = cText(buf[:])
	if c.Codecs != "" {
		if err := status(a.codecs(h, c.Codecs)); err != nil {
			r.Close()
			return nil, err
		}
	}
	return r, nil
}

// Close interrupts active pollers. Core owns registry handles and protects
// concurrent lookups during shutdown, so a long poll never blocks Close.
func (r *Receiver) Close() {
	if h := r.handle.Swap(0); h != 0 {
		r.api.stop(h)
	}
}

func (r *Receiver) SetPolicy(pin string, firstLocked bool) error {
	if strings.ContainsRune(pin, 0) {
		return errInput
	}
	return status(r.api.policy(r.handle.Load(), optional(pin), asFlag(firstLocked)))
}
