// Package airplay owns one isolated media adapter and its two DNS-SD records.
package airplay

import (
	"crypto/sha256"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"math"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"sync"
	"sync/atomic"
	"time"

	"github.com/libp2p/zeroconf/v2"
	"net"
	"strings"
	"unicode"
	"unicode/utf8"
)

type Receiver struct {
	port     atomic.Uint32
	services []*zeroconf.Server
	cmd      *exec.Cmd
	input    io.WriteCloser
	done     chan struct{}
	close    sync.Once
}
type Event struct {
	Kind     string
	Data     []byte
	Key      bool
	PTS      uint32
	URL      string
	Value    float64
	ExitCode uint32
}

func findInterface(host string) (net.Interface, error) {
	ip := net.ParseIP(host)
	if ip.To4() != nil && ip.IsPrivate() {
		interfaces, err := net.Interfaces()
		if err != nil {
			return net.Interface{}, err
		}
		for _, iface := range interfaces {
			if iface.Flags&(net.FlagUp|net.FlagMulticast) != net.FlagUp|net.FlagMulticast {
				continue
			}
			addrs, _ := iface.Addrs()
			for _, a := range addrs {
				if n, ok := a.(*net.IPNet); ok && ip.Equal(n.IP) {
					return iface, nil
				}
			}
		}
	}
	return net.Interface{}, errors.New("AirPlay requires a local LAN interface")
}

// Startup failures surfaced by the UI must never include paths or host names.
type launchError string

func (e launchError) Error() string { return string(e) }

func StartupMessage(err error) string {
	if message, ok := err.(launchError); ok {
		return string(message)
	}
	return "AirPlay 接收组件启动失败"
}

func (r *Receiver) waitExit() uint32 {
	r.input.Close()
	watchdog := time.AfterFunc(750*time.Millisecond, func() { r.cmd.Process.Kill() })
	r.cmd.Wait()
	watchdog.Stop()
	return uint32(r.cmd.ProcessState.ExitCode())
}

func Start(name, deviceID, host string, onEvent func(Event)) (*Receiver, error) {
	return StartMirror(name, deviceID, host, "1920 1080 60", onEvent)
}

func (r *Receiver) SetMirrorMode(mode string) error {
	_, err := fmt.Fprintln(r.input, "D "+mode)
	return err
}

func StartMirror(name, deviceID, host, mode string, onEvent func(Event)) (*Receiver, error) {

	if name == "" || name != strings.TrimSpace(name) || len(name) > 50 || deviceID == "" || !utf8.ValidString(name) || strings.IndexFunc(name, unicode.IsControl) >= 0 || strings.Contains(strings.ToLower(name), ".local") || onEvent == nil {
		return nil, errors.New("invalid AirPlay receiver configuration")
	}
	iface, err := findInterface(host)
	if err != nil {
		return nil, err
	}
	me, err := os.Executable()
	if err != nil {
		return nil, err
	}
	helper := filepath.Join(filepath.Dir(me), "quickscreen-airplay.exe")
	info, err := os.Lstat(helper)
	if err != nil || !info.Mode().IsRegular() {
		return nil, launchError("缺少 AirPlay 接收组件，请完整解压或重新安装")
	}
	hash := sha256.Sum256([]byte("QuickScreen.AirPlay." + deviceID))
	addr := fmt.Sprintf("02:%X:%X:%X:%X:%X", hash[0:1], hash[1:2], hash[2:3], hash[3:4], hash[4:5])
	key := strings.ReplaceAll(addr, ":", "")
	r := &Receiver{cmd: exec.Command(helper, name, addr), done: make(chan struct{})}
	r.cmd.Dir = filepath.Dir(helper)
	r.cmd.Env = append(os.Environ(), "QS_MIRROR_MODE="+mode)
	hideConsole(r.cmd)
	if r.input, err = r.cmd.StdinPipe(); err != nil {
		return nil, err
	}
	pipe, err := r.cmd.StdoutPipe()
	if err != nil {
		r.input.Close()
		return nil, err
	}
	if err = r.cmd.Start(); err != nil {
		return nil, err
	}
	timer := time.AfterFunc(4*time.Second, func() { r.cmd.Process.Kill() })
	raop, err := readRecord(pipe, 'N')
	var air []string
	if err == nil {
		air, err = readRecord(pipe, 'D')
	}
	var port uint64
	if err == nil {
		var kind byte
		var p []byte
		kind, p, err = read(pipe)
		if err == nil && kind == 'R' {
			port, err = strconv.ParseUint(string(p), 10, 16)
		}
	}
	// The listener can bind successfully even if the command pipe is
	// unusable. Never publish a receiver before a complete round trip.
	stage := "初始化"
	if err == nil && port != 0 {
		stage = "控制通道"
		if _, err = io.WriteString(r.input, "Q\n"); err == nil {
			var kind byte
			var payload []byte
			kind, payload, err = read(pipe)
			if err == nil && (kind != 'K' || len(payload) != 0) {
				err = errors.New("invalid control reply")
			}
		}
	}
	if !timer.Stop() {
		r.waitExit()
		return nil, launchError("AirPlay " + stage + "超时")
	}
	if err != nil || port == 0 {
		return nil, launchError(fmt.Sprintf("AirPlay %s失败（0x%08X）", stage, r.waitExit()))
	}
	hostname := "qs-air-" + strings.ToLower(key)
	instance := strings.NewReplacer("\\", "\\\\", ".", "\\.").Replace(name)
	for _, svc := range []struct {
		instance, kind string
		txt            []string
	}{
		{key + "@" + instance, "_raop._tcp", raop},
		{instance, "_airplay._tcp", air},
	} {
		reg, err := zeroconf.RegisterProxy(svc.instance, svc.kind, "local.", int(port), hostname, []string{host}, svc.txt, []net.Interface{iface})
		if err != nil {
			for _, s := range r.services {
				s.Shutdown()
			}
			r.waitExit()
			return nil, launchError("AirPlay 局域网服务注册失败")
		}
		r.services = append(r.services, reg)
	}
	r.port.Store(uint32(port))
	go func() {
		r.readEvents(pipe, onEvent)
		// Let the OS report the real exit status. A forced kill here masks
		// Windows exception codes. Bound the wait for a broken protocol.
		code := r.waitExit()
		close(r.done)
		if r.Port() != 0 {
			r.Stop()
			onEvent(Event{Kind: "exit", ExitCode: code})
		}
	}()
	return r, nil
}

func read(pipe io.Reader) (byte, []byte, error) {
	var header [5]byte
	if _, err := io.ReadFull(pipe, header[:]); err != nil {
		return 0, nil, err
	}
	size := binary.BigEndian.Uint32(header[1:])
	if size > 16<<20 {
		return 0, nil, errors.New("oversized event")
	}
	body := make([]byte, size)
	_, err := io.ReadFull(pipe, body)
	return header[0], body, err
}

func readRecord(pipe io.Reader, want byte) ([]string, error) {
	k, b, err := read(pipe)
	if err != nil || k != want || len(b) == 0 || len(b) > 4096 {
		return nil, errors.New("missing AirPlay discovery records")
	}
	var txt []string
	for len(b) > 0 {
		n := int(b[0])
		if n == 0 || n >= len(b) {
			return nil, errors.New("invalid AirPlay discovery record")
		}
		txt = append(txt, string(b[1:n+1]))
		b = b[n+1:]
	}
	return txt, nil
}

func (r *Receiver) readEvents(pipe io.Reader, onEvent func(Event)) {
	media := ""
	for r.Port() != 0 {
		k, b, err := read(pipe)
		if err != nil || r.Port() == 0 {
			return
		}
		var e Event
		switch k {
		case 'V', 'H':
			if len(b) <= 5 {
				continue
			}
			media = "video"
			e = Event{Kind: "h264", PTS: binary.BigEndian.Uint32(b), Key: b[4] != 0, Data: b[5:]}
			if k == 'H' {
				e.Kind = "hevc"
			}
		case 'A':
			if len(b) == 0 || len(b)%4 != 0 {
				continue
			}
			if media == "" {
				media = "audio"
			}
			e = Event{Kind: "pcm", Data: b}
		case 'U', 'J':
			var position float64
			if k == 'J' {
				raw, location, ok := strings.Cut(string(b), "\n")
				v, err := strconv.ParseFloat(raw, 64)
				if !ok || err != nil || !finite(v) || v <= 0 || v > 1e7 || !r.LocalPlaylist(location) {
					continue
				}
				position, b = v, []byte(location)
			}
			if len(b) > 8192 || !utf8.Valid(b) {
				continue
			}
			u, err := url.Parse(string(b))
			if err != nil || u.User != nil || u.Hostname() == "" || (u.Scheme != "http" && u.Scheme != "https") {
				continue
			}
			media = "video"
			e = Event{Kind: "url", URL: string(b), Value: position}
		case 'B', 'E':
			if media == "" || k == 'B' && media != "audio" {
				continue
			}
			media = ""
			e.Kind = "end"
		case 'L', 'T', 'S':
			v, err := strconv.ParseFloat(string(b), 64)
			if err != nil || !finite(v) || v < 0 {
				continue
			}
			e = Event{Kind: map[byte]string{'L': "volume", 'T': "rate", 'S': "seek"}[k], Value: v}
		default:
			continue
		}
		onEvent(e)
	}
}
func finite(v float64) bool      { return !math.IsInf(v, 0) && !math.IsNaN(v) }
func (r *Receiver) Port() uint16 { return uint16(r.port.Load()) }
func (r *Receiver) LocalPlaylist(raw string) bool {
	p := r.Port()
	return p != 0 && raw == fmt.Sprintf("http://localhost:%d/master.m3u8", p)
}
func (r *Receiver) Update(position, duration, rate float64, ready, buffering bool) {
	if r.Port() == 0 || !finite(position) || !finite(duration) || !finite(rate) {
		return
	}
	readyInt, bufferInt := 0, 0
	if ready {
		readyInt = 1
	}
	if buffering {
		bufferInt = 1
	}
	fmt.Fprintf(r.input, "P %.9g %.9g %.9g %d %d\n", position, duration, rate, readyInt, bufferInt)
}
func (r *Receiver) Stop() {
	r.close.Do(func() {
		r.port.Store(0)
		r.input.Close()
		for _, s := range r.services {
			s.Shutdown()
		}
		// A callback may stop its own receiver. Never wait for that callback.
		go func() {
			select {
			case <-r.done:
			case <-time.After(750 * time.Millisecond):
				r.cmd.Process.Kill()
			}
		}()
	})
}
