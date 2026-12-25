package main

import (
	"crypto/sha256"
	"fmt"
	"github.com/egoist/mygo"
	"github.com/egoist/mygo/ui"
	"math"
	"quickscreen/internal/receiver"
	"time"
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
	visible              bool
	menuOpen             bool
	cursorDeadline       time.Time
}

// mpv creates its video output asynchronously. Until output is configured
// the Win32 video host is only a blank rectangle with no OSD.
func waitingForPicture(v receiver.State) bool {
	return v.AirHandoff || (v.Video && !v.Media.PictureReady && v.RemoteQR == "")
}

func showVideoHost(v receiver.State) bool {
	return v.Video && v.RemoteQR == "" && !waitingForPicture(v)
}

// SetThreadExecutionState is thread-local. Both the receiver updates and
// native window messages run on MyGo's UI thread.
type receiverPower struct {
	requested, minimized, suspended, held bool
	apply                                 func(bool) bool
}

func (p *receiverPower) configure(v receiver.State, routed bool) {
	p.requested = routed && v.Visible() && (v.Mode == "fullscreen" || v.KeepScreenOn)
	p.sync()
}

func (p *receiverPower) sync() {
	want := p.requested && !p.minimized && !p.suspended
	if want != p.held && p.apply(want) {
		p.held = want
	}
}

func (p *receiverPower) release() {
	p.requested = false
	p.sync()
}

func (p *receiverPower) blockScreenSaver(command uintptr) bool {
	// The power request alone does not suppress SC_SCREENSAVE.
	// Leave secure savers and explicit power commands to Windows.
	const scScreenSave, scfIsSecure = 0xf140, 0x0001
	return p.held && command&0xfff0 == scScreenSave && command&scfIsSecure == 0
}

func (o *outputWindow) show(v receiver.State) {
	old := o.seen
	o.seen = v
	visible := v.Visible()
	refreshCursor := !o.visible || v.Mode != old.Mode || (v.Current != nil && o.lastScreen != v.Current.ID)
	if !visible || refreshCursor {
		o.cursorDeadline = time.Time{}
	}
	var d mygo.Display
	var ok bool
	if visible {
		d, ok = o.displays[v.Current.ID]
	}
	o.native.power.configure(v, ok)
	if !ok {
		if o.visible {
			o.native.Video(false)
			o.w.Hide()
			o.visible = false
		}
		return
	}
	screen := v.Current.ID
	mode := v.Mode
	full := o.w.IsFullScreen()
	if o.lastMode != mode || o.lastScreen != screen || full != (mode == "fullscreen") {
		if full {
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
	if !showVideoHost(v) || refreshCursor || !showVideoHost(old) {
		o.w.Invalidate()
	}
}

const receiverCursorDelay = 5 * time.Second

// MyGo owns the client cursor, including above the input-disabled mpv host.
// Schedule only the next timeout. Paints and incoming frames never postpone it.
func (o *outputWindow) updateCursor(c *ui.Context, root ui.Element) bool {
	if o.seen.Mode != "fullscreen" || !o.seen.Visible() || o.menuOpen ||
		!c.WindowActive() || c.WindowHidden() || !root.Hovered() {
		o.cursorDeadline = time.Time{}
		return false
	}
	if o.cursorDeadline.IsZero() {
		o.cursorDeadline = c.Now().Add(receiverCursorDelay)
	}
	if remaining := o.cursorDeadline.Sub(c.Now()); remaining > 0 {
		c.After(remaining)
		return false
	}
	root.Cursor(ui.CursorNone)
	return true
}

func (o *outputWindow) content(s *receiver.Service) func(*ui.Context) {
	return func(c *ui.Context) {
		// MyGo's client surface is a child HWND. It consumes left clicks
		// before they can reach the native frame, even behind video.
		root := c.Root().Background(ui.Hex("#080e17"))
		hidden := o.updateCursor(c, root)
		root.HandleInput(func(e ui.InputEvent) bool {
			if e.Kind == ui.InputPointerDown && e.Button == 0 && e.Clicks > 0 && e.Clicks%2 == 0 && o.seen.Visible() {
				o.send("double", nil)
				return true
			}
			switch e.Kind {
			case ui.InputPointerMove, ui.InputPointerDown, ui.InputPointerUp, ui.InputScroll:
				if !o.cursorDeadline.IsZero() {
					o.cursorDeadline = e.Time.Add(receiverCursorDelay)
				}
				return hidden // rebuild now to restore the local cursor
			}
			return false
		})
		if !o.seen.Visible() || showVideoHost(o.seen) {
			return
		}
		if waitingForPicture(o.seen) {
			w, h := c.Size()
			p := standbyCanvas{w: w, h: h, scale: 1}
			p.loading(c, o.seen.LoadingScalePct)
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
}
