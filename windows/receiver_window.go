package main

import (
	"crypto/sha256"
	"fmt"
	"github.com/egoist/mygo"
	"github.com/egoist/mygo/ui"
	"math"
	"quickscreen/internal/receiver"
)

func monitorTarget(d mygo.Display) receiver.Screen {
	key, w, h, hz := currentMonitor(d.Label)
	if key == "" {
		key = d.Label
	}
	if key == "" {
		key = fmt.Sprint(d.ID)
	}
	if w == 0 || h == 0 {
		w = int(math.Round(float64(d.Bounds.Width) * d.ScaleFactor))
		h = int(math.Round(float64(d.Bounds.Height) * d.ScaleFactor))
	}
	if hz < 2 {
		hz = 60
	}
	return receiver.Screen{ID: fmt.Sprintf("%x", sha256.Sum256([]byte("QuickScreen.output."+key)))[:32], Width: w, Height: h, Hz: hz, LogicalWidth: d.Bounds.Width, LogicalHeight: d.Bounds.Height}
}
func outputBounds(d mygo.Display, mode string) mygo.Rectangle {
	area := d.WorkArea
	w := min(960, area.Width*8/10, area.Height*8/10*16/9)
	if mode == "pip" {
		w = min(400, area.Width/3)
	}
	h := w * 9 / 16
	x, y := (area.Width-w)/2, (area.Height-h)/2
	if mode == "pip" {
		x = area.Width - w - 24
		y = area.Height - h - 24
	}
	return mygo.Rectangle{X: area.X + x, Y: area.Y + y, Width: w, Height: h}
}

type outputWindow struct {
	w                    *mygo.Window
	native               *nativeOutput
	seen                 receiver.State
	standby              standbyView
	displays             map[string]mygo.Display
	send                 receiveAction
	unbindDismiss        func()
	lastMode, lastScreen string
	visible, awake       bool
}

// mpv creates its video output asynchronously. Until it reports dimensions
// the Win32 video host is only a blank rectangle with no OSD.
func waitingForPicture(v receiver.State) bool {
	return v.OnDemand && v.Video && v.Media.Width == 0 && v.Media.Position == 0 && v.RemoteQR == ""
}

func showVideoHost(v receiver.State) bool {
	return v.Video && v.RemoteQR == "" && !waitingForPicture(v)
}

func (o *outputWindow) show(v receiver.State) {
	old := o.seen
	o.seen = v
	visible := v.Visible()
	awake := visible && v.KeepScreenOn
	if o.awake != awake {
		preventSleep(awake)
		o.awake = awake
	}
	if !visible {
		if o.visible {
			o.native.Video(false)
			o.w.Hide()
			o.visible = false
		}
		return
	}
	screen := v.Current.ID
	d, ok := o.displays[screen]
	if !ok {
		o.native.Video(false)
		o.w.Hide()
		o.visible = false
		return
	}
	mode := v.Mode
	if o.lastMode != mode || o.lastScreen != screen {
		if o.lastMode == "fullscreen" {
			o.w.SetFullScreen(false)
		}
		o.native.PiP(mode == "pip")
		if o.lastScreen != screen || mode != "fullscreen" {
			o.w.SetBounds(outputBounds(d, mode))
		}
		if mode == "fullscreen" {
			o.w.SetFullScreen(true)
		}
		o.lastMode = mode
		o.lastScreen = screen
	}
	if !o.visible || old.AlwaysOnTop != v.AlwaysOnTop || old.Mode != mode {
		o.w.SetAlwaysOnTop(v.AlwaysOnTop || mode == "pip")
	}
	if !o.visible || showVideoHost(old) != showVideoHost(v) {
		o.native.Video(showVideoHost(v))
	}
	if !o.visible || v.Focus != old.Focus {
		o.visible = true
		if o.w.IsMinimized() {
			o.w.Restore()
		}
		o.w.Show()
		o.w.Focus()
	}
	if !showVideoHost(v) {
		o.w.Invalidate()
	}
}
func (o *outputWindow) content(s *receiver.Service) func(*ui.Context) {
	return func(c *ui.Context) {
		// MyGo's client surface is a child HWND. It consumes left clicks
		// before they can reach the native frame, even behind video.
		c.Root().Background(ui.Hex("#080e17")).HandleInput(func(e ui.InputEvent) bool {
			if e.Kind == ui.InputPointerDown && e.Button == 0 && e.Clicks > 0 && e.Clicks%2 == 0 && o.seen.Visible() {
				o.send("double", nil)
				return true
			}
			return false
		})
		if !o.seen.Visible() || showVideoHost(o.seen) {
			return
		}
		if waitingForPicture(o.seen) {
			w, h := c.Size()
			p := standbyCanvas{w: w, h: h, scale: 1}
			p.text(c, "正在加载视频…", 0, h/2-10, w, 16, 500, 1, ui.Hex("#e2e8f0"), true)
			if o.seen.Debug && o.seen.HUD != "" {
				p.debug(c, o.seen.HUD)
			}
		} else {
			o.standby.render(c, o.seen, s.Image, o.seen.HUD)
		}
	}
}

func (o *outputWindow) create(s *receiver.Service) error {
	o.w = mygo.NewWindow(mygo.WindowOptions{Title: "QuickScreen · 接收", Width: 960, Height: 540, MinWidth: 240, MinHeight: 135, Hidden: true, Content: ui.View(o.content(s))})
	o.standby.invalidate = o.w.Invalidate
	native, e := attachOutput(o.w.NativeHandle(), func(a string) { o.send(a, nil) })
	if e != nil {
		return e
	}
	o.native = native
	o.w.OnResize(o.native.Resize)
	o.unbindDismiss = o.w.OnClose(func(e *mygo.CloseEvent) { e.PreventDefault(); o.send("dismiss", nil) })
	return nil
}

// Application.Quit asks even hidden windows for permission to close. Remove
// only the user-dismiss handler after the player has released its native HWND.
func (o *outputWindow) releaseForQuit() {
	if o.unbindDismiss != nil {
		o.unbindDismiss()
		o.unbindDismiss = nil
	}
	o.native.Close()
	preventSleep(false)
}
