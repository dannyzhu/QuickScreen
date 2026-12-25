//go:build !windows

package main

import (
	"errors"
	"time"
)

func doubleClickDelay() time.Duration { return 500 * time.Millisecond }

type nativeOutput struct {
	Handle uintptr
	power  receiverPower
}

func attachOutput(uintptr, func(string)) (*nativeOutput, error) {
	return nil, errors.New("此接收窗口仅适用于 Windows")
}
func (*nativeOutput) Resize()    {}
func (*nativeOutput) Video(bool) {}
func (*nativeOutput) PiP(bool)   {}
func (*nativeOutput) Close()     {}
