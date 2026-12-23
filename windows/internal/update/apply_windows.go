package update

import (
	_ "embed"
	"golang.org/x/sys/windows"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"syscall"
)

//go:embed install.ps1
var installScript string

func (p Package) Apply(path string, restart bool) error {
	dir, err := windows.GetSystemDirectory()
	if err != nil {
		return err
	}
	exe, err := os.Executable()
	if err != nil {
		return err
	}
	value := "no"
	if restart {
		value = "yes"
	}
	cmd := exec.Command(filepath.Join(dir, "WindowsPowerShell", "v1.0", "powershell.exe"), "-NoProfile", "-NonInteractive", "-Command", installScript)
	cmd.Dir = dir
	cmd.SysProcAttr = &syscall.SysProcAttr{HideWindow: true, CreationFlags: windows.CREATE_NO_WINDOW}
	cmd.Env = append(os.Environ(), "QS_PID="+strconv.Itoa(os.Getpid()), "QS_PACKAGE="+path, "QS_SHA256="+p.SHA256, "QS_TARGET="+filepath.Dir(exe), "QS_RESTART="+value)
	return cmd.Start()
}
