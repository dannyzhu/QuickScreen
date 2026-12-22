//go:build !windows

package main

func currentMonitor(string) (string, int, int, int) { return "", 0, 0, 0 }
func preventSleep(bool)                             {}
