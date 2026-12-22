package direct

import (
	"os"
	"path/filepath"
	"sync"
	"testing"

	"golang.org/x/sys/windows"
)

// Keep the module loaded for the lifetime of its function pointers. Never use
// PATH or the working directory to locate the engine or its dependencies.
var engine = sync.OnceValues(func() (windows.Handle, error) {
	exe, err := os.Executable()
	if err != nil {
		return 0, err
	}
	path := filepath.Join(filepath.Dir(exe), "Qsengine.dll")
	if _, err := os.Stat(path); os.IsNotExist(err) && testing.Testing() {
		path = nativePath("Qsengine.dll")
	}
	return windows.LoadLibraryEx(path, 0, windows.LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR|windows.LOAD_LIBRARY_SEARCH_SYSTEM32)
})

func lookup(name string) (uintptr, error) {
	mod, err := engine()
	if err != nil {
		return 0, err
	}
	return windows.GetProcAddress(mod, name)
}
