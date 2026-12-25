package main

import (
	"fmt"
	"github.com/egoist/mygo"
	"os"
	"path/filepath"
	"quickscreen/internal/app"
	"quickscreen/internal/receiver"
	"reflect"
	"slices"
	"time"
)

type receiveRequest struct {
	action string
	args   map[string]any
}
type receiverController struct {
	service          *receiver.Service
	viewer           outputWindow
	commands         chan receiveRequest
	closing, stopped bool
}

func withoutSelf(v app.Snapshot, id string) app.Snapshot {
	if id != "" {
		v.Devices = slices.DeleteFunc(slices.Clone(v.Devices), func(d app.DiscoveredDevice) bool { return d.ID == id })
	}
	return v
}
func (d *desktop) acceptSnapshot(v app.Snapshot) {
	if d.a == nil {
		return
	}
	if d.receiver != nil && v.IsActiveOrConnecting() != d.a.Snap.IsActiveOrConnecting() {
		d.receiver.send("sending", map[string]any{"active": v.IsActiveOrConnecting()})
	}
	d.a.ApplySnapshot(withoutSelf(v, d.a.Receive.DeviceID))
}
func (r *receiverController) send(action string, args map[string]any) {
	if r.closing {
		return
	}
	if action == "menu" {
		go mygo.RunOnMain(func() {
			if !r.closing {
				v := &r.viewer
				v.menuOpen = true
				v.w.Invalidate()
				mygo.NewMenu(outputMenu(v.seen, r.send)).Popup(v.w)
				v.menuOpen = false
				v.cursorDeadline = time.Time{}
				v.w.Invalidate()
			}
		})
		return
	}
	select {
	case r.commands <- receiveRequest{action, args}:
	default:
		// Never block a native callback waiting on a decoder or settings I/O.
		go func() { r.commands <- receiveRequest{action, args} }()
	}
}
func (r *receiverController) updateScreens() {
	displays := mygo.Screen.Displays()
	r.viewer.displays = map[string]mygo.Display{}
	var list []receiver.Screen
	for _, d := range displays {
		m := monitorTarget(d)
		if d.Primary {
			list = append([]receiver.Screen{m}, list...)
		} else {
			list = append(list, m)
		}
		r.viewer.displays[m.ID] = d
	}
	r.send("screens", map[string]any{"screens": list})
}
func (d *desktop) setupReceiver() {
	dir, e := os.UserConfigDir()
	if e != nil {
		return
	}
	s := receiver.New(filepath.Join(dir, "QuickScreen", "Receiver"), resolvedAppVersion())
	r := &receiverController{service: s, commands: make(chan receiveRequest, 64)}
	d.receiver = r
	r.viewer.send = r.send
	d.a.Receive = s.Status()
	d.a.OnReceive = r.send
	if e = r.viewer.create(s); e != nil {
		d.a.Receive.Warning = e.Error()
		d.a.OnReceive = func(action string, args map[string]any) {
			if action == "settings" {
				if u, err := s.SettingsURL(); err == nil {
					d.OpenSettings(u)
				}
			}
		}
		d.receiver = nil
		return
	}
	r.updateScreens()
	mygo.Screen.OnDisplaysChanged(r.updateScreens)
	r.viewer.w.OnMove(func() {
		o := &r.viewer
		if !o.visible || o.seen.OutputScreen != "auto" {
			return
		}
		display := mygo.Screen.DisplayMatching(o.w.Bounds())
		for id, screen := range o.displays {
			if display.ID == screen.ID && o.lastScreen != id {
				o.lastScreen = id
				r.send("moved", map[string]any{"id": id})
				break
			}
		}
	})
	mygo.App.OnBeforeQuit(func(e *mygo.QuitEvent) {
		if r.stopped || e.SessionEnding {
			d.quitting = true
			return
		}
		e.PreventDefault()
		if !r.closing {
			r.send("quit", nil)
			r.closing = true
			r.viewer.w.Hide()
		}
	})
	go r.run(d, r.viewer.native.Handle)
}
func (r *receiverController) run(d *desktop, hwnd uintptr) {
	tick := time.NewTicker(200 * time.Millisecond)
	defer tick.Stop()
	s := r.service
	warning := ""
	var until time.Time
	var last receiver.State
	for {
		var q receiveRequest
		select {
		case q = <-r.commands:
		case <-tick.C:
		}
		a := q.args
		var err error
		var settings string
		switch q.action {
		case "quit":
			s.Close()
			mygo.RunOnMain(func() {
				r.viewer.releaseForQuit()
				r.stopped = true
				mygo.App.Quit()
			})
			return
		case "refresh":
			s.Refresh()
		case "start":
			err = s.Start("", hwnd)
		case "stop":
			s.Close()
		case "suspend":
			s.Suspend()
		case "resume":
			err = s.Resume()
		case "sending":
			s.SetSending(a["active"] == true)
		case "screens":
			s.SetScreens(a["screens"].([]receiver.Screen), "")
		case "moved":
			s.SetScreens(s.Status().Screens, a["id"].(string))
		case "configure":
			err = s.Configure(a)
		case "settings":
			settings, err = s.SettingsURL()
		case "show":
			s.Show()
		case "copy":
			v := s.Status()
			mygo.RunOnMain(func() { mygo.Clipboard.WriteText(fmt.Sprintf("%s:%d", v.Host, v.ControlPort)) })
		case "end":
			s.End()
		case "dismiss":
			s.End()
			err = s.Dismiss()
		case "window", "pip", "fullscreen":
			s.SetMode(q.action)
		case "double":
			s.ToggleFullscreen()
		case "pause":
			if id, ok := a["movie"].(uint64); ok {
				err = s.ToggleMovie(id)
			} else {
				err = s.Playback("toggle", "")
			}
		case "playback":
			err = s.Playback(a["action"].(string), a["value"].(string))
		case "remote":
			err = s.Remote()
		case "louder", "quieter":
			v := s.Status()
			n := 5
			if q.action == "quieter" {
				n = -5
			}
			err = s.Configure(map[string]any{"volume": max(0, min(100, v.Volume+n))})
		}
		v := s.Tick()
		if q.action != "" {
			warning = ""
		}
		if err != nil {
			warning = err.Error()
			until = time.Now().Add(10 * time.Second)
		}
		if warning != "" && time.Now().Before(until) {
			v.Warning = warning
		}
		if q.action == "" && reflect.DeepEqual(v, last) {
			continue
		}
		last = v
		mygo.RunOnMain(func() {
			if r.closing {
				return
			}
			d.a.Receive = v
			if v.Enabled && v.DeviceID != "" {
				d.a.Snap = withoutSelf(d.a.Snap, v.DeviceID)
			}
			r.viewer.show(v)
			if settings != "" {
				if d.OpenSettings(settings) != nil {
					d.a.Receive.Warning = "无法打开本机设置。"
				}
			}
			d.invalidate()
		})
	}
}
