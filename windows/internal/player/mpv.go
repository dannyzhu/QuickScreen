//go:build windows || darwin

package player

import (
	"github.com/ebitengine/purego"
	"runtime"
	"strconv"
	"sync"
	"sync/atomic"
	"syscall"
	"unsafe"
)

var mpvSymbols = []string{"create", "initialize", "terminate_destroy", "set_option_string", "get_property", "set_property_string", "command", "command_async", "free", "stream_cb_add_ro"}

func byteString(p *byte) string {
	if p == nil {
		return ""
	}
	n := 0
	for n < 8192 && *(*byte)(unsafe.Add(unsafe.Pointer(p), n)) != 0 {
		n++
	}
	return string(unsafe.Slice(p, n))
}

type mpv struct {
	fn map[string]uintptr
	h  uintptr
}

func cs(s string) *byte { p, _ := syscall.BytePtrFromString(s); return p }
func ret(v uintptr) error {
	if int32(v) < 0 {
		return errPlayer
	}
	return nil
}
func (m *mpv) destroy() { purego.SyscallN(m.fn["terminate_destroy"], m.h) }
func (m *mpv) pair(cmd, k, v string) error {
	a, b := cs(k), cs(v)
	if a == nil || b == nil {
		return errPlayer
	}
	r, _, _ := purego.SyscallN(m.fn[cmd], m.h, uintptr(unsafe.Pointer(a)), uintptr(unsafe.Pointer(b)))
	return ret(r)
}
func (m *mpv) set(k, v string) error { return m.pair("set_property_string", k, v) }
func (m *mpv) get(key string) string {
	var p *byte
	purego.SyscallN(m.fn["get_property"], m.h, uintptr(unsafe.Pointer(cs(key))), 1, uintptr(unsafe.Pointer(&p)))
	if p == nil {
		return ""
	}
	defer purego.SyscallN(m.fn["free"], uintptr(unsafe.Pointer(p)))
	return byteString(p)
}
func (m *mpv) command(args ...string) error { return m.invoke(false, args...) }
func (m *mpv) invoke(async bool, args ...string) error {
	argv := make([]*byte, len(args)+1)
	for i, s := range args {
		argv[i] = cs(s)
		if argv[i] == nil {
			return errPlayer
		}
	}
	var r uintptr
	if async {
		r, _, _ = purego.SyscallN(m.fn["command_async"], m.h, 0, uintptr(unsafe.Pointer(&argv[0])))
	} else {
		r, _, _ = purego.SyscallN(m.fn["command"], m.h, uintptr(unsafe.Pointer(&argv[0])))
	}
	runtime.KeepAlive(argv)
	return ret(r)
}
func openMPV(hwnd uintptr, fn map[string]uintptr) (engine, error) {
	h, _, _ := purego.SyscallN(fn["create"])
	if h == 0 {
		return nil, errPlayer
	}
	m := &mpv{fn, h}
	opts := map[string]string{
		"config": "no", "load-scripts": "no", "ytdl": "no", "autoload-files": "no", "sub-auto": "no", "audio-file-auto": "no",
		"osc": "no", "input-default-bindings": "no", "input-vo-keyboard": "no", "input-cursor-passthrough": "yes",
		"terminal": "no", "idle": "yes", "keep-open": "no", "save-position-on-quit": "no", "resume-playback": "no",
		"hwdec": "auto-safe", "vo": "gpu", "gpu-api": "d3d11", "gpu-context": "d3d11", "gpu-sw": "yes",
		"hls-bitrate": "max", "network-timeout": "12", "cache-secs": "8", "cache-on-disk": "no", "sid": "no",
		"osd-level": "0", "force-window": "no",
	}
	if hwnd == 0 {
		opts["vo"] = "null"
	} else {
		opts["wid"] = strconv.FormatUint(uint64(hwnd), 10)
	}
	for k, v := range opts {
		if err := m.pair("set_option_string", k, v); err != nil {
			switch k {
			case "config", "load-scripts", "wid", "autoload-files", "input-default-bindings", "sub-auto", "audio-file-auto", "vo":
				m.destroy()
				return nil, errPlayer
			}
		}
	}
	r, _, _ := purego.SyscallN(fn["initialize"], h)
	if ret(r) != nil {
		m.destroy()
		return nil, errPlayer
	}
	r, _, _ = purego.SyscallN(fn["stream_cb_add_ro"], h, uintptr(unsafe.Pointer(cs("qslive"))), 0, openCallback)
	if ret(r) != nil {
		m.destroy()
		return nil, errPlayer
	}
	return m, nil
}

var streams sync.Map
var nextStream atomic.Uint64

func (m *mpv) register(s *Stream) (string, func(), error) {
	id := uintptr(nextStream.Add(1))
	streams.Store(id, s)
	return "qslive://" + strconv.FormatUint(uint64(id), 10), func() { streams.Delete(id) }, nil
}

type cbInfo struct{ cookie, read, seek, size, close, cancel uintptr }

var closeCallback = purego.NewCallback(func(cookie uintptr) uintptr {
	if s, ok := streams.Load(cookie); ok {
		s.(*Stream).Close()
	}
	return 0
})
var readCallback = purego.NewCallback(func(cookie uintptr, buffer *byte, size uintptr) uintptr {
	if s, ok := streams.Load(cookie); ok && buffer != nil {
		n, _ := s.(*Stream).Read(unsafe.Slice(buffer, min(size, 1<<24)))
		return uintptr(n)
	}
	return 0
})
var openCallback = purego.NewCallback(func(_ uintptr, uri *byte, info *cbInfo) uintptr {
	raw := byteString(uri)
	if len(raw) < 10 {
		return ^uintptr(0)
	}
	id, err := strconv.ParseUint(raw[9:], 10, 64)
	if _, ok := streams.Load(uintptr(id)); err != nil || !ok {
		return ^uintptr(0)
	}
	*info = cbInfo{cookie: uintptr(id), read: readCallback, close: closeCallback, cancel: closeCallback}
	return 0
})
