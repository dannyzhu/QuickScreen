//go:build windows

package main

import (
	"errors"
	"sync"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

var (
	outputUser     = windows.NewLazySystemDLL("user32.dll")
	outputControls = windows.NewLazySystemDLL("comctl32.dll")
	outputWTS      = windows.NewLazySystemDLL("wtsapi32.dll")
	outputSubclass = outputControls.NewProc("SetWindowSubclass")
	outputRemove   = outputControls.NewProc("RemoveWindowSubclass")
	outputDefault  = outputControls.NewProc("DefSubclassProc")
	outputProc     = windows.NewCallback(outputWndProc)
	outputRoots    sync.Map
)

const (
	outputStyle        = ^uintptr(15) // GWL_STYLE
	outputClipChildren = 0x02000000
	outputChrome       = 0x00cf0000
	outputPopup        = 0x80000000
)

type nativeOutput struct {
	pressed                                bool
	power                                  receiverPower
	lastClick                              time.Time
	lastX, lastY                           int
	Handle                                 uintptr
	parent                                 uintptr
	onAction                               func(string)
	saved                                  uintptr
	addedClip, pip, locked, sleep, visible bool
}

func doubleClickDelay() time.Duration {
	ms, _, _ := outputUser.NewProc("GetDoubleClickTime").Call()
	return time.Duration(ms) * time.Millisecond
}

// The video subtree is disabled for input. MyGo handles client clicks on its
// surface. Keep a fallback for input delivered directly to the frame.
func attachOutput(hwnd uintptr, onAction func(string)) (*nativeOutput, error) {
	if hwnd == 0 || onAction == nil {
		return nil, errors.New("无效的接收窗口")
	}
	n := &nativeOutput{parent: hwnd, onAction: onAction, power: receiverPower{apply: preventSleep}}
	if _, exists := outputRoots.LoadOrStore(hwnd, n); exists {
		return nil, errors.New("接收窗口已绑定")
	}
	class, _ := windows.UTF16PtrFromString("Static")
	child, _, err := outputUser.NewProc("CreateWindowExW").Call(0, uintptr(unsafe.Pointer(class)), 0,
		0x40000000|0x08000000|outputClipChildren|0x04000000|4, 0, 0, 1, 1, hwnd, 0, 0, 0) // WS_CHILD | WS_DISABLED | WS_CLIPSIBLINGS | SS_BLACKRECT
	if child == 0 {
		outputRoots.Delete(hwnd)
		return nil, err
	}
	n.Handle = child
	if ok, _, e := outputSubclass.Call(hwnd, outputProc, hwnd, 0); ok == 0 {
		outputRoots.Delete(hwnd)
		outputUser.NewProc("DestroyWindow").Call(child)
		return nil, e
	}
	if ok, _, e := outputWTS.NewProc("WTSRegisterSessionNotification").Call(hwnd, 0); ok == 0 {
		n.Close()
		return nil, e
	}
	if s := n.style(); s&outputClipChildren == 0 {
		n.addedClip = true
		n.setStyle(s | outputClipChildren)
	}
	n.Resize()
	return n, nil
}
func (n *nativeOutput) style() uintptr {
	v, _, _ := outputUser.NewProc("GetWindowLongPtrW").Call(n.parent, outputStyle)
	return v
}
func (n *nativeOutput) setStyle(style uintptr) {
	outputUser.NewProc("SetWindowLongPtrW").Call(n.parent, outputStyle, style)
	outputUser.NewProc("SetWindowPos").Call(n.parent, 0, 0, 0, 0, 0, 0x37) // frame changed without activation/move
}
func (n *nativeOutput) PiP(enable bool) {
	if n.parent == 0 || n.pip == enable {
		return
	}
	n.pip = enable
	s := n.style()
	if enable {
		n.saved = s & (outputChrome | outputPopup)
		n.setStyle((s &^ outputChrome) | outputPopup)
	} else {
		n.setStyle((s &^ (outputChrome | outputPopup)) | n.saved)
	}
	n.Resize()
}
func (n *nativeOutput) Video(visible bool) {
	if n.Handle == 0 {
		return
	}
	n.visible = visible
	if visible && !n.locked && !n.sleep {
		n.Resize()
		outputUser.NewProc("ShowWindow").Call(n.Handle, 4)
	} else {
		outputUser.NewProc("ShowWindow").Call(n.Handle, 0)
		outputUser.NewProc("InvalidateRect").Call(n.parent, 0, 1)
	}
}
func (n *nativeOutput) Resize() {
	if n.Handle == 0 {
		return
	}
	var r struct{ Left, Top, Right, Bottom int32 }
	if ok, _, _ := outputUser.NewProc("GetClientRect").Call(n.parent, uintptr(unsafe.Pointer(&r))); ok != 0 && r.Right > 0 && r.Bottom > 0 {
		outputUser.NewProc("SetWindowPos").Call(n.Handle, 0, 0, 0, uintptr(r.Right), uintptr(r.Bottom), 0x10)
	}
}
func (n *nativeOutput) Close() {
	n.power.release()
	if n.parent == 0 {
		return
	}
	n.PiP(false)
	parent := n.parent
	outputRoots.Delete(parent)
	outputRemove.Call(parent, outputProc, parent)
	outputWTS.NewProc("WTSUnRegisterSessionNotification").Call(parent)
	if n.Handle != 0 {
		outputUser.NewProc("DestroyWindow").Call(n.Handle)
		n.Handle = 0
	}
	if n.addedClip {
		n.setStyle(n.style() &^ outputClipChildren)
	}
	n.parent = 0
}
func outputWndProc(hwnd, msg, w, l, id, data uintptr) uintptr {
	if v, ok := outputRoots.Load(hwnd); ok {
		n := v.(*nativeOutput)
		paused := n.locked || n.sleep
		switch msg {
		case 0x82: // WM_NCDESTROY, all children are already gone.
			n.power.release()
			outputWTS.NewProc("WTSUnRegisterSessionNotification").Call(hwnd)
			outputRoots.Delete(hwnd)
			n.parent = 0
			n.Handle = 0
		case 0x112: // WM_SYSCOMMAND
			if n.power.blockScreenSaver(w) {
				return 0
			}
		case 0x5: // WM_SIZE
			n.power.minimized = w == 1 // SIZE_MINIMIZED
			n.power.sync()
			n.Resize()
		case 0x2b1: // WM_WTSSESSION_CHANGE
			switch w {
			case 2, 4, 7:
				n.locked = true
			case 1, 3, 8:
				n.locked = false
			}
		case 0x218: // WM_POWERBROADCAST
			switch w {
			case 4:
				n.sleep = true
			case 7, 18:
				n.sleep = false
			}
		case 0x201:
			// The main MyGo window class does not set CS_DBLCLKS.
			x, y := int(int16(l)), int(int16(l>>16))
			now := time.Now()
			dx, _, _ := outputUser.NewProc("GetSystemMetrics").Call(36)
			dy, _, _ := outputUser.NewProc("GetSystemMetrics").Call(37)
			if now.Sub(n.lastClick) <= doubleClickDelay() && 2*max(x-n.lastX, n.lastX-x) <= int(dx) && 2*max(y-n.lastY, n.lastY-y) <= int(dy) {
				n.pressed = false
				n.lastClick = time.Time{}
				n.onAction("double")
				return 0
			}
			n.lastClick = now
			n.lastX = x
			n.lastY = y
			n.pressed = true
		case 0x202: // WM_LBUTTONUP
			x, y := int(int16(l)), int(int16(l>>16))
			if n.pressed && max(x-n.lastX, n.lastX-x, y-n.lastY, n.lastY-y) < 4 {
				n.onAction("click")
			}
			n.pressed = false
		case 0x1f, 0x215: // cancel mode, capture lost
			n.pressed = false
		case 0x203:
			n.pressed = false
			n.lastClick = time.Time{}
			n.onAction("double")
			return 0
		case 0x205, 0x7b:
			n.onAction("menu")
			return 0
		case 0x100:
			if l&(1<<30) == 0 {
				switch w {
				case 0x20:
					for _, modifier := range []uintptr{0x10, 0x11, 0x12, 0x5b, 0x5c} {
						if state, _, _ := outputUser.NewProc("GetKeyState").Call(modifier); state&0x8000 != 0 {
							return 0
						}
					}
					n.onAction("pause")
					return 0
				case 0x1b:
					n.onAction("window")
					return 0
				case 'K':
					if ctrl, _, _ := outputUser.NewProc("GetKeyState").Call(0x11); ctrl&0x8000 != 0 {
						n.onAction("menu")
						return 0
					}
				}
			}
		}
		if paused != (n.locked || n.sleep) {
			n.power.suspended = n.locked || n.sleep
			n.power.sync()
			if paused {
				n.onAction("resume")
			} else {
				n.Video(false)
				n.onAction("suspend")
			}
		}
	}
	r, _, _ := outputDefault.Call(hwnd, msg, w, l)
	return r
}
