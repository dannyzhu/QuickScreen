//go:build receiverprobe

package main

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"runtime"
	"testing"
	"time"

	"github.com/egoist/mygo"
	"quickscreen/internal/app"
)

// The Windows probe also exercises the native UI before quitting. Each
// process uses an isolated config and only the loopback interface.
var checkReceiverClicks func(*receiverController) error

func TestReceiverWindowAllowsApplicationQuit(t *testing.T) {
	if os.Getenv("QS_TEST_WINDOWS_PLAYER") != "1" {
		t.Skip("requires an interactive desktop and staged platform binding")
	}
	modes := []string{"hidden", "visible", "dismiss", "listening"}
	if checkReceiverClicks != nil {
		modes = append(modes, "clicks")
	}
	for _, mode := range modes {
		t.Run(mode, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
			defer cancel()
			cmd := exec.CommandContext(ctx, os.Args[0], "-test.run=^$")
			temp := t.TempDir()
			cmd.Env = append(os.Environ(), "QS_QUIT_TEST_CHILD="+mode, "HOME="+temp, "AppData="+temp)
			if out, err := cmd.CombinedOutput(); err != nil {
				t.Fatalf("quit failed: %v %s", err, out)
			}
		})
	}
}

func TestMain(m *testing.M) {
	mode := os.Getenv("QS_QUIT_TEST_CHILD")
	if mode == "" {
		os.Exit(m.Run())
	}
	runtime.LockOSThread()
	d := &desktop{a: &app.App{}}
	cancelled := 0
	mygo.App.OnQuitCanceled(func() {
		cancelled++
		if cancelled > 1 {
			fmt.Fprintln(os.Stderr, "receiver vetoed quit after shutdown")
			os.Exit(3)
		}
	})
	mygo.App.WhenReady(func() {
		d.setupReceiver()
		if d.receiver == nil {
			os.Exit(4)
		}
		w := d.receiver.viewer.w
		if mode != "hidden" {
			w.Show()
		}
		if mode == "listening" || mode == "clicks" {
			// Keep the owner thread pumping while the native player attaches.
			go func() {
				if err := d.receiver.service.Start("127.0.0.1", d.receiver.viewer.native.Handle); err != nil {
					fmt.Fprintln(os.Stderr, err)
					os.Exit(8)
				}
				if mode == "clicks" {
					if err := checkReceiverClicks(d.receiver); err != nil {
						fmt.Fprintln(os.Stderr, err)
						os.Exit(9)
					}
				}
				mygo.RunOnMain(d.Quit)
			}()
			return
		}
		if mode == "dismiss" {
			w.Close()
			if w.IsDestroyed() {
				os.Exit(5)
			}
		}
		d.Quit()
	})
	if err := mygo.App.Run(); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(6)
	}
	if d.receiver == nil || !d.receiver.stopped || !d.receiver.viewer.w.IsDestroyed() || d.receiver.service.Status().Enabled {
		os.Exit(7)
	}
	os.Exit(0)
}
