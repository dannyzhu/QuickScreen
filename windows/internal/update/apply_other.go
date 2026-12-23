//go:build !windows

package update

func (p Package) Apply(path string, restart bool) error { return invalid }
