//go:build !windows

package player

func newEngine(uintptr) (engine, error) { return nil, errPlayer }
func newSound(int, int) (sound, error)  { return nil, errPlayer }
