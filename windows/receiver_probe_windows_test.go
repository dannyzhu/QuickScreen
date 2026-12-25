//go:build receiverprobe && windows

package main

import (
	"fmt"
	"os"
	"runtime"
	"testing"
	"time"
	"unsafe"

	"github.com/egoist/mygo"
	"golang.org/x/sys/windows"
	"quickscreen/internal/direct"
	"quickscreen/internal/receiver"
)

// Run beside the packaged DLLs. Only the generated colour bars in probe.h264
// are sent. Pump the window on its owning thread while mpv creates its child.
func TestWindowsDirectPlayback(t *testing.T) {
	if os.Getenv("QS_TEST_WINDOWS_PLAYER") != "1" {
		t.Skip("requires staged DLLs and a Windows interactive session")
	}
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	user := windows.NewLazySystemDLL("user32.dll")
	class, _ := windows.UTF16PtrFromString("Static")
	title, _ := windows.UTF16PtrFromString("QuickScreen - synthetic Direct test")
	h, _, e := user.NewProc("CreateWindowExW").Call(0, uintptr(unsafe.Pointer(class)), uintptr(unsafe.Pointer(title)), 0xcf0000, 80, 80, 800, 480, 0, 0, 0, 0)
	if h == 0 {
		t.Fatal(e)
	}
	defer user.NewProc("DestroyWindow").Call(h)
	out, err := attachOutput(h, func(string) {})
	if err != nil {
		t.Fatal(err)
	}
	defer out.Close()
	out.Video(true)
	user.NewProc("ShowWindow").Call(h, 4)
	s := receiver.New(t.TempDir(), "test")
	s.SetScreens([]receiver.Screen{{ID: "test", Width: 1920, Height: 1080, LogicalWidth: 1920, LogicalHeight: 1080, Hz: 60}}, "test")
	if err := s.Configure(map[string]any{"presentation": "standby"}); err != nil {
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() {
		done <- func() error {
			defer s.Close()
			if err := s.Start("127.0.0.1", out.Handle); err != nil {
				return err
			}
			v := s.Status()
			sent := make(chan error, 1)
			go func() { sent <- direct.SendProbe("127.0.0.1", uint16(v.ControlPort)) }()
			decoded := 0
			deadline := time.Now().Add(14 * time.Second)
			for time.Now().Before(deadline) {
				v = s.Tick()
				if v.Source == "Direct" && v.Media.Width == 1280 && v.Media.Height == 720 {
					decoded++
					if decoded == 1 {
						t.Log("decoded 1280x720", v.Media.Codec)
					}
				}
				select {
				case err := <-sent:
					if err != nil {
						return err
					}
					sent = nil
				default:
				}
				if sent == nil && v.Source == "" && v.Visible() && !v.Video && !v.Busy && decoded > 10 {
					return nil
				}
				time.Sleep(80 * time.Millisecond)
			}
			return fmt.Errorf("decoded samples=%d source=%q visible=%v busy=%v", decoded, v.Source, v.Visible(), v.Busy)
		}()
	}()
	var msg [8]uintptr
	peek, dispatch := user.NewProc("PeekMessageW"), user.NewProc("DispatchMessageW")
	for {
		select {
		case err := <-done:
			if err != nil {
				t.Fatal(err)
			}
			return
		default:
		}
		p := uintptr(unsafe.Pointer(&msg[0]))
		for {
			ok, _, _ := peek.Call(p, 0, 0, 0, 1)
			if ok == 0 {
				break
			}
			dispatch.Call(p)
		}
		time.Sleep(time.Millisecond)
	}
}

func init() { checkReceiverClicks = probeReceiverClicks }

// Exercise the actual MyGo content HWND, not just the outer frame. Send
// messages only to our own child, without moving the desktop pointer.
func probeReceiverClicks(r *receiverController) error {
	if err := r.service.Configure(map[string]any{"presentation": "standby", "displayMode": "window"}); err != nil {
		return err
	}
	wait := func(mode string, video bool) error {
		var got string
		for deadline := time.Now().Add(3 * time.Second); time.Now().Before(deadline); {
			ok := false
			mygo.RunOnMain(func() {
				v := &r.viewer
				full := v.w.IsFullScreen()
				ok = v.visible && v.seen.Mode == mode && v.seen.Video == video && full == (mode == "fullscreen") && v.native.pip == (mode == "pip")
				got = fmt.Sprintf("visible=%v mode=%s video=%v fullscreen=%v pip=%v", v.visible, v.seen.Mode, v.seen.Video, full, v.native.pip)
			})
			if ok {
				return nil
			}
			time.Sleep(20 * time.Millisecond)
		}
		return fmt.Errorf("want %s video=%v, got %s", mode, video, got)
	}
	childAt := outputUser.NewProc("ChildWindowFromPointEx")
	send := outputUser.NewProc("SendMessageW")
	double := func(want string, video bool) error {
		var child uintptr
		mygo.RunOnMain(func() {
			root := r.viewer.w.NativeHandle()
			// POINT passed by value on both Windows targets. Ignore hidden
			// and disabled surfaces, including the decoder's host.
			child, _, _ = childAt.Call(root, 60<<32|60, 3)
			if child == root || child == 0 {
				child = 0
				return
			}
			const point = 60<<16 | 60
			for range 2 {
				send.Call(child, 0x201, 1, point)
				send.Call(child, 0x202, 0, point)
			}
		})
		if child == 0 {
			return fmt.Errorf("no receiver content window")
		}
		return wait(want, video)
	}
	if err := wait("window", false); err != nil {
		return err
	}
	r.send("fullscreen", nil)
	if err := wait("fullscreen", false); err != nil {
		return err
	}
	// Simulate a native restore without a change to the local display choice.
	mygo.RunOnMain(func() { r.viewer.w.SetFullScreen(false) })
	r.send("show", nil)
	if err := wait("fullscreen", false); err != nil {
		return err
	}
	r.send("window", nil)
	if err := wait("window", false); err != nil {
		return err
	}
	for _, video := range []bool{false, true} {
		var sent chan error
		if video {
			sent = make(chan error, 1)
			port := uint16(r.service.Status().ControlPort)
			go func() { sent <- direct.SendProbe("127.0.0.1", port) }()
			if err := wait("window", true); err != nil {
				return err
			}
		}
		for _, mode := range []string{"window", "pip"} {
			if mode == "pip" {
				r.send("pip", nil)
				if err := wait("pip", video); err != nil {
					return err
				}
			}
			if err := double("fullscreen", video); err != nil {
				return err
			}
			if err := double("window", video); err != nil {
				return err
			}
		}
		if video {
			if err := double("fullscreen", true); err != nil {
				return err
			}
			if err := <-sent; err != nil {
				return err
			}
			return wait("fullscreen", false)
		}
	}
	return nil
}
