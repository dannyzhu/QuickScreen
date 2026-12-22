package direct

import (
	"sync"

	"github.com/ebitengine/purego"
)

var engine = sync.OnceValues(func() (uintptr, error) {
	return purego.Dlopen(nativePath("libQsengine.dylib"), purego.RTLD_NOW|purego.RTLD_LOCAL)
})

func lookup(name string) (uintptr, error) {
	mod, err := engine()
	if err != nil {
		return 0, err
	}
	return purego.Dlsym(mod, name)
}
