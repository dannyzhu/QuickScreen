package player

import (
	"golang.org/x/sys/windows"
	"runtime"
	"sync/atomic"
	"time"
	"unsafe"
)

var winmm = windows.NewLazySystemDLL("winmm.dll")
var (
	waveOpen      = winmm.NewProc("waveOutOpen")
	wavePrepare   = winmm.NewProc("waveOutPrepareHeader")
	waveWrite     = winmm.NewProc("waveOutWrite")
	waveUnprepare = winmm.NewProc("waveOutUnprepareHeader")
	waveReset     = winmm.NewProc("waveOutReset")
	waveClose     = winmm.NewProc("waveOutClose")
)

type waveFormat struct {
	format, channels   uint16
	rate, perSecond    uint32
	block, bits, extra uint16
}
type waveHeader struct {
	data             *byte
	length, recorded uint32
	user             uintptr
	flags, loops     uint32
	next, reserved   uintptr
}
type output struct {
	handle   uintptr
	event    windows.Handle
	jitter   *Jitter
	volume   atomic.Int32
	quitting atomic.Bool
	done     chan struct{}
	position atomic.Uint32
	last     atomic.Int64
}

func newSound(rate, channels int) (sound, error) {
	e, err := windows.CreateEvent(nil, 0, 0, nil)
	if err != nil {
		return nil, errPlayer
	}
	a := &output{event: e, jitter: NewJitter(rate, channels), done: make(chan struct{})}
	format := waveFormat{1, uint16(channels), uint32(rate), uint32(rate * channels * 2), uint16(channels * 2), 16, 0}
	r, _, _ := waveOpen.Call(uintptr(unsafe.Pointer(&a.handle)), 0xffffffff, uintptr(unsafe.Pointer(&format)), uintptr(e), 0, 0x50000)
	if r != 0 {
		windows.CloseHandle(e)
		return nil, errPlayer
	}
	go a.render()
	return a, nil
}
func (a *output) gain(v int) { a.volume.Store(int32(v)) }
func (a *output) push(b []byte, pts uint32) {
	a.jitter.Push(b, pts, time.Now())
	windows.SetEvent(a.event)
}
func (a *output) stats() AudioStats { return a.jitter.Stats() }
func (a *output) clock() (uint32, bool) {
	elapsed := time.Now().UnixMilli() - a.last.Load()
	return a.position.Load() + uint32(elapsed), elapsed >= 0 && elapsed < 60
}
func (a *output) stop() {
	a.quitting.Store(true)
	windows.SetEvent(a.event)
	<-a.done
	windows.CloseHandle(a.event)
}

// Only this goroutine touches waveOut buffers. It never waits for the UI,
// the video decoder or the network and keeps at most 30 ms in the device.
func (a *output) render() {
	defer close(a.done)
	defer waveClose.Call(a.handle)
	var headers [3]waveHeader
	var pin runtime.Pinner
	pin.Pin(&headers)
	defer pin.Unpin()
	const size = unsafe.Sizeof(waveHeader{})
	defer func() {
		waveReset.Call(a.handle)
		for i := range headers {
			if headers[i].data != nil {
				waveUnprepare.Call(a.handle, uintptr(unsafe.Pointer(&headers[i])), size)
			}
		}
	}()
	n := a.jitter.rate / 100 * a.jitter.stride
	for i := range headers {
		b := make([]byte, n)
		pin.Pin(&b[0])
		h := &headers[i]
		h.data = &b[0]
		h.length = uint32(n)
		if r, _, _ := wavePrepare.Call(a.handle, uintptr(unsafe.Pointer(h)), size); r != 0 {
			return
		}
	}
	next := 0
	for !a.quitting.Load() {
		used := 0
		for i := range headers {
			if atomic.LoadUint32(&headers[i].flags)&16 != 0 {
				used++
			}
		}
		for used < len(headers) && !a.quitting.Load() {
			h := &headers[next]
			if atomic.LoadUint32(&h.flags)&16 != 0 {
				break
			}
			b, pts := a.jitter.Pull(int(a.volume.Load()))
			if len(b) == 0 {
				break
			}
			copy(unsafe.Slice(h.data, n), b)
			if r, _, _ := waveWrite.Call(a.handle, uintptr(unsafe.Pointer(h)), size); r != 0 {
				return
			}
			a.position.Store(pts - uint32(used*10))
			a.last.Store(time.Now().UnixMilli())
			next = (next + 1) % len(headers)
			used++
		}
		windows.WaitForSingleObject(a.event, 50)
	}
}
