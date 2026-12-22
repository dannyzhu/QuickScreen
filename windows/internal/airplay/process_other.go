//go:build !windows

package airplay

import "os/exec"

func hideConsole(*exec.Cmd) {}
