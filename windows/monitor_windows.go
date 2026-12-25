//go:build windows

package main

import (
	"golang.org/x/sys/windows"
	"unsafe"
)

// Monitor names stay local. An interface path survives monitor reordering
// better than HMONITOR, which is valid only for one display topology.
func currentMonitor(label string) (id string, w, h, hz int) {
	name, e := windows.UTF16PtrFromString(label)
	if e != nil || label == "" {
		return
	}
	var dev struct {
		Size        uint32
		Name        [32]uint16
		Description [128]uint16
		Flags       uint32
		ID, Key     [128]uint16
	}
	dev.Size = uint32(unsafe.Sizeof(dev))
	api := windows.NewLazySystemDLL("user32.dll")
	if ok, _, _ := api.NewProc("EnumDisplayDevicesW").Call(uintptr(unsafe.Pointer(name)), 0, uintptr(unsafe.Pointer(&dev)), 1); ok != 0 {
		id = windows.UTF16ToString(dev.ID[:])
	}
	var mode struct {
		Name                          [32]uint16
		Spec, Driver, Size, Extra     uint16
		Fields                        uint32
		Rest                          [96]byte
		Bpp, Width, Height, Flags, Hz uint32
		Tail                          [8]uint32
	}
	mode.Size = uint16(unsafe.Sizeof(mode))
	if ok, _, _ := api.NewProc("EnumDisplaySettingsW").Call(uintptr(unsafe.Pointer(name)), 0xffffffff, uintptr(unsafe.Pointer(&mode))); ok != 0 {
		w, h, hz = int(mode.Width), int(mode.Height), int(mode.Hz)
	}
	return
}

// ES_CONTINUOUS remains in effect until released on this same thread.
var setExecutionState = windows.NewLazySystemDLL("kernel32.dll").NewProc("SetThreadExecutionState")

func preventSleep(on bool) bool {
	flags := uintptr(0x80000000)
	if on {
		flags |= 0x00000003 // ES_DISPLAY_REQUIRED | ES_SYSTEM_REQUIRED
	}
	previous, _, _ := setExecutionState.Call(flags)
	return previous != 0
}
