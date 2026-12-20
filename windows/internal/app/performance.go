package app

import (
	"errors"
	"os"
	"os/exec"
	"path/filepath"
)

// Shared with the Rust recorder. The marker persists between launches and
// changing it never requires a streaming session to reconnect.
func performanceDir() string {
	base := os.Getenv("LOCALAPPDATA")
	if base == "" {
		return ""
	}
	return filepath.Join(base, "QuickScreen", "Logs")
}

func performanceEnabled() bool {
	dir := performanceDir()
	if dir == "" {
		return false
	}
	info, err := os.Stat(filepath.Join(dir, "performance.enabled"))
	return err == nil && info.Mode().IsRegular()
}

func setPerformanceEnabled(enabled bool) error {
	dir := performanceDir()
	if dir == "" {
		return errors.New("找不到本机应用数据目录")
	}
	marker := filepath.Join(dir, "performance.enabled")
	if !enabled {
		err := os.Remove(marker)
		if errors.Is(err, os.ErrNotExist) {
			return nil
		}
		return err
	}
	if err := os.MkdirAll(dir, 0700); err != nil {
		return err
	}
	return os.WriteFile(marker, nil, 0600)
}

func openPerformanceDir() error {
	dir := performanceDir()
	if dir == "" {
		return errors.New("找不到本机应用数据目录")
	}
	if err := os.MkdirAll(dir, 0700); err != nil {
		return err
	}
	cmd := exec.Command("explorer.exe", dir)
	if err := cmd.Start(); err != nil {
		return err
	}
	go cmd.Wait()
	return nil
}
