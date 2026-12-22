//go:build !windows

package receiver

func wicImage([]byte) ([]byte, error) { return nil, errInvalid }
