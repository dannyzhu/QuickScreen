package main

import (
	"bytes"
	"context"
	_ "embed"
	"image"
	"image/color"
	"image/png"
	"log"
	"os"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/egoist/mygo"
	"github.com/egoist/mygo/ui"

	"quickscreen/internal/app"
	"quickscreen/internal/qsengine"
)

//go:embed resources/icon.png
var embeddedAppIconPNG []byte

// version is the fallback app version (major.minor.patch) when not packaged
// by mygo build (which injects mygo.json's "version" into mygo.App.Version()).
var version = "1.1.98"

func resolvedAppVersion() string {
	if v := strings.TrimSpace(mygo.App.Version()); v != "" {
		return v
	}
	return version
}

type desktop struct {
	receiver *receiverController
	a        *app.App
	be       *app.EngineBackend
	main     *mygo.Window
	tray     *mygo.Tray
	trayCtl  *trayFlyoutController
	quitting bool
}

func (d *desktop) TitleBar(c *ui.Context) ui.TitleBar { return c.TitleBar() }

func (d *desktop) closeTrayFlyout() {
	if d.trayCtl != nil {
		d.trayCtl.Close()
	}
}

func (d *desktop) OpenSettings(localURL string) error { return mygo.Shell.OpenExternal(localURL) }

func (d *desktop) OpenMain() {
	d.closeTrayFlyout()
	if d.main == nil {
		return
	}
	d.main.Restore()
	d.main.Show()
	d.main.Focus()
}

func (d *desktop) SetSkipTaskbar(on bool) {
	if d.main != nil {
		d.main.SetSkipTaskbar(on)
	}
}

func (d *desktop) Quit() {
	d.closeTrayFlyout()
	d.quitting = true
	mygo.App.Quit()
}

func (d *desktop) invalidate() {
	if d.main != nil {
		d.main.Invalidate()
	}
	if d.trayCtl != nil {
		d.trayCtl.Invalidate()
	}
}

// parseMuteWatchdogPID returns (pid, true) if invoked as `--restore-mute-watchdog <pid>`.
func parseMuteWatchdogPID(args []string) (uint32, bool) {
	for i := 0; i < len(args); i++ {
		if args[i] == "--restore-mute-watchdog" && i+1 < len(args) {
			v, err := strconv.ParseUint(strings.TrimSpace(args[i+1]), 10, 32)
			if err == nil && v > 0 {
				return uint32(v), true
			}
			return 0, true
		}
		if rest, ok := strings.CutPrefix(args[i], "--restore-mute-watchdog="); ok {
			v, err := strconv.ParseUint(strings.TrimSpace(rest), 10, 32)
			if err == nil && v > 0 {
				return uint32(v), true
			}
			return 0, true
		}
	}
	return 0, false
}

func main() {
	// Crash-safe audio mute recovery watchdog MUST run before RequestSingleInstanceLock
	// so it can execute alongside the primary QuickScreen GUI process.
	if pid, ok := parseMuteWatchdogPID(os.Args[1:]); ok {
		if pid > 0 {
			if eng, err := qsengine.NewEngine(); err == nil {
				eng.RunMuteWatchdog(pid)
			} else {
				log.Printf("[QuickScreen] mute watchdog failed to load qsengine: %v", err)
			}
		}
		return
	}

	if !mygo.App.RequestSingleInstanceLock() {
		return
	}

	d := &desktop{}
	mygo.App.OnSecondInstance(func(_ []string, _ string) {
		d.OpenMain()
	})

	mygo.App.WhenReady(func() {
		eng, err := qsengine.NewEngine()
		if err != nil {
			mygo.Dialog.Message(mygo.MessageOptions{
				Type:    mygo.MessageError,
				Title:   "QuickScreen 启动失败",
				Message: "无法加载 QuickScreen 原生投屏引擎 (Qsengine)。",
				Detail:  err.Error(),
			})
			log.Fatal(err)
		}

		// Recover any stale system mute left behind by a previous crashed session.
		_ = eng.RecoverStaleMute()

		d.be = app.NewEngineBackend(eng, func(fn func()) {
			mygo.RunOnMain(func() {
				fn()
				d.invalidate()
			})
		})

		demo := slices.Contains(os.Args[1:], "--demo") || os.Getenv("QUICKSCREEN_DEMO") == "1"
		initialSnap, err := d.be.Start(resolvedAppVersion(), demo, func(snap app.Snapshot) {
			if d.a != nil {
				d.acceptSnapshot(snap)
			}
		})
		if err != nil {
			mygo.Dialog.Message(mygo.MessageOptions{
				Type:    mygo.MessageError,
				Title:   "QuickScreen 初始化失败",
				Message: "原生投屏引擎初始化失败。",
				Detail:  err.Error(),
			})
			log.Fatal(err)
		}

		d.a = app.New(initialSnap, d.be, d)

		mygo.App.OnWillQuit(func(e *mygo.QuitEvent) {
			if e.SessionEnding {
				d.a.Updates.Path = ""
			}
			d.quitting = true
			d.closeTrayFlyout()
			if d.tray != nil {
				d.tray.Destroy()
				d.tray = nil
			}
		})
		mygo.App.OnQuit(func() {
			if d.be != nil {
				ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
				defer cancel()
				_ = d.be.Shutdown(ctx)
			}
			d.applyUpdates()
		})

		d.main = mygo.NewWindow(mygo.WindowOptions{
			Title:     "QuickScreen",
			Width:     912,
			Height:    768,
			MinWidth:  820,
			MinHeight: 680,
			StateKey:  "main-v2",
			Content:   ui.View(d.a.View),
		})
		if iconBytes := scaledIconPNG(48); len(iconBytes) > 0 {
			_ = d.main.SetIcon(iconBytes)
		}
		d.main.SetSkipTaskbar(initialSnap.TrayOnlyMode)
		if !demo {
			d.setupReceiver()
			d.setupUpdates()
		}
		d.main.OnFocus(func() {
			if d.receiver != nil {
				d.receiver.send("status", nil)
			}
		})

		// Closing the main window hides to system tray so active casts stay alive.
		d.main.OnClose(func(e *mygo.CloseEvent) {
			if !d.quitting {
				e.PreventDefault()
				d.main.Hide()
			}
		})
		mygo.App.OnActivate(func(hasVisible bool) {
			if !hasVisible {
				d.OpenMain()
			}
		})

		d.trayIcon()
		snapshotIfAsked(d)
	})

	if err := mygo.App.Run(); err != nil {
		log.Fatal(err)
	}
}

func (d *desktop) trayIcon() {
	iconBytes := scaledIconPNG(32)
	t, err := mygo.NewTray(mygo.TrayOptions{
		Icon:           iconBytes,
		IconIsTemplate: false,
		ToolTip:        "QuickScreen",
	})
	if err != nil {
		log.Printf("[QuickScreen] tray init warning: %v", err)
		return
	}
	d.tray = t
	d.trayCtl = newTrayFlyoutController(func() trayFlyoutWindow {
		return mygo.NewFlyout(mygo.FlyoutOptions{
			Tray:         t,
			Placement:    mygo.PlacementBottom,
			Gap:          6,
			Width:        336,
			Height:       460,
			FitContent:   true,
			MinWidth:     336,
			MaxWidth:     336,
			Focusable:    true,
			Shadow:       true,
			CornerRadius: 12,
			Content: ui.View(func(c *ui.Context) {
				d.a.TrayView(
					c,
					d.OpenMain,
					func() {
						d.OpenMain()
						d.a.OpenQuickConnectModal()
						d.invalidate()
					},
					d.Quit,
				)
			}),
		})
	})
	t.OnClick(d.trayCtl.Toggle)
	t.OnRightClick(d.trayCtl.Toggle)
}

// scaledIconPNG downscales embeddedAppIconPNG into a crisp square PNG of side×side
// using area-averaged box sampling for the tray and window icon.
func scaledIconPNG(side int) []byte {
	src, err := png.Decode(bytes.NewReader(embeddedAppIconPNG))
	if err != nil {
		return fallbackTrayPNG(side)
	}
	b := src.Bounds()
	sw, sh := b.Dx(), b.Dy()
	if sw <= 0 || sh <= 0 {
		return fallbackTrayPNG(side)
	}
	dst := image.NewNRGBA(image.Rect(0, 0, side, side))
	for dy := 0; dy < side; dy++ {
		sy0 := b.Min.Y + (dy*sh)/side
		sy1 := b.Min.Y + ((dy+1)*sh)/side
		if sy1 <= sy0 {
			sy1 = sy0 + 1
		}
		for dx := 0; dx < side; dx++ {
			sx0 := b.Min.X + (dx*sw)/side
			sx1 := b.Min.X + ((dx+1)*sw)/side
			if sx1 <= sx0 {
				sx1 = sx0 + 1
			}
			var rSum, gSum, bSum, aSum, cnt uint64
			for y := sy0; y < sy1 && y < b.Max.Y; y++ {
				for x := sx0; x < sx1 && x < b.Max.X; x++ {
					r, g, bl, a := src.At(x, y).RGBA()
					rSum += uint64(r >> 8)
					gSum += uint64(g >> 8)
					bSum += uint64(bl >> 8)
					aSum += uint64(a >> 8)
					cnt++
				}
			}
			if cnt > 0 {
				dst.SetNRGBA(dx, dy, color.NRGBA{
					R: uint8(rSum / cnt),
					G: uint8(gSum / cnt),
					B: uint8(bSum / cnt),
					A: uint8(aSum / cnt),
				})
			}
		}
	}
	var out bytes.Buffer
	if err := png.Encode(&out, dst); err != nil {
		return fallbackTrayPNG(side)
	}
	return out.Bytes()
}

func fallbackTrayPNG(side int) []byte {
	img := image.NewNRGBA(image.Rect(0, 0, side, side))
	for y := 4; y < side-4; y++ {
		for x := 4; x < side-4; x++ {
			img.SetNRGBA(x, y, color.NRGBA{R: 10, G: 122, B: 255, A: 255})
		}
	}
	var b bytes.Buffer
	_ = png.Encode(&b, img)
	return b.Bytes()
}

// snapshotIfAsked captures the rendered desktop window to $QUICKSCREEN_SNAPSHOT and quits.
func snapshotIfAsked(d *desktop) {
	path := os.Getenv("QUICKSCREEN_SNAPSHOT")
	if path == "" {
		return
	}
	go func() {
		time.Sleep(1500 * time.Millisecond)
		mygo.RunOnMain(func() {
			if b, err := d.main.CapturePage(); err == nil {
				_ = os.WriteFile(path, b, 0o644)
			} else {
				log.Printf("[QuickScreen] snapshot capture failed: %v", err)
			}
			d.Quit()
		})
	}()
}
