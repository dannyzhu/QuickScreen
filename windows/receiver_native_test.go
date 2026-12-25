//go:build windows

package main

import (
	"golang.org/x/sys/windows"
	"runtime"
	"testing"
	"unsafe"
)

func TestOutputWindowVisibilityModesAndActions(t *testing.T) {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	user := windows.NewLazySystemDLL("user32.dll")
	class, _ := windows.UTF16PtrFromString("Static")
	h, _, e := user.NewProc("CreateWindowExW").Call(0, uintptr(unsafe.Pointer(class)), 0, 0xcf0000, 10, 10, 600, 400, 0, 0, 0, 0)
	if h == 0 {
		t.Fatal(e)
	}
	defer user.NewProc("DestroyWindow").Call(h)
	var events []string
	output, err := attachOutput(h, func(s string) { events = append(events, s) })
	if err != nil {
		t.Fatal(err)
	}
	style := func(w uintptr) uintptr { s, _, _ := user.NewProc("GetWindowLongPtrW").Call(w, ^uintptr(15)); return s }
	if output.Handle == 0 || style(output.Handle)&0x10000000 != 0 {
		t.Fatal("must be hidden on attach")
	}
	output.Video(true)
	if style(output.Handle)&0x18000000 != 0x18000000 {
		t.Fatal("output must be visible with mouse passthrough")
	}
	output.Video(false)
	output.PiP(true)
	if style(h)&0xc00000 != 0 {
		t.Fatal("PiP caption visible")
	}
	output.PiP(false)
	if style(h)&0xc00000 == 0 {
		t.Fatal("lost title bar")
	}
	send := user.NewProc("SendMessageW")
	defer output.Close()
	output.power.requested = true
	output.power.sync()
	if !output.power.held {
		t.Fatal("display power request failed")
	}
	send.Call(h, 0x5, 1, 0) // WM_SIZE, SIZE_MINIMIZED
	if output.power.held {
		t.Fatal("kept minimized display awake")
	}
	send.Call(h, 0x5, 0, 0)
	if !output.power.held {
		t.Fatal("missing power request after restore")
	}
	for _, m := range [][2]uintptr{{0x201, 1}, {0x201, 1}, {0x205, 0}, {0x100, 32}, {0x100, 27}, {0x2b1, 7}, {0x218, 4}, {0x218, 18}, {0x2b1, 8}} {
		send.Call(h, m[0], m[1], 0)
	}
	if len(events) != 6 || events[0] != "double" || events[1] != "menu" || events[2] != "pause" || events[3] != "window" || events[4] != "suspend" || events[5] != "resume" {
		t.Fatal(events)
	}
	output.Close()
	output.Close()
	if output.power.held {
		t.Fatal("kept display awake after close")
	}
	send.Call(h, 0x100, 27, 0)
	if len(events) != 6 {
		t.Fatal("hook retained")
	}
}
