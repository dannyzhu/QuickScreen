package player

import (
	"golang.org/x/sys/windows"
	"os"
	"path/filepath"
	"sync"
)

// Keep libmpv loaded for the process lifetime. Neither the current directory
// nor PATH is consulted for it or its dependent Vulkan loader.
var loadMPV = sync.OnceValues(func() (map[string]uintptr, error) {
	exe, err := os.Executable()
	if err != nil {
		return nil, errPlayer
	}
	dll, err := windows.LoadLibraryEx(filepath.Join(filepath.Dir(exe), "libmpv-2.dll"), 0, windows.LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR|windows.LOAD_LIBRARY_SEARCH_SYSTEM32)
	if err != nil {
		return nil, errPlayer
	}
	symbols := make(map[string]uintptr)
	for _, s := range mpvSymbols {
		fn, e := windows.GetProcAddress(dll, "mpv_"+s)
		if e != nil {
			return nil, errPlayer
		}
		symbols[s] = fn
	}
	return symbols, nil
})

func newEngine(hwnd uintptr) (engine, error) {
	fn, e := loadMPV()
	if e != nil {
		return nil, e
	}
	return openMPV(hwnd, fn)
}
