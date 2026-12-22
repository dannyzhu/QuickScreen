//go:build !windows && !darwin

package direct

import "errors"

func lookup(string) (uintptr, error) {
	return 0, errors.New("Direct receiver unavailable on this platform")
}
