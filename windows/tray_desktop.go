package main

import "time"

// trayFlyoutWindow is the minimal subset of *mygo.Window needed to manage
// the lifecycle of a system-tray flyout panel.
type trayFlyoutWindow interface {
	Close()
	Invalidate()
	OnClosed(fn func()) func()
}

// trayFlyoutController manages a lazily-created tray flyout panel.
// Creating the flyout on click guarantees Tray.Bounds() has exact OS coordinates,
// and clearing the reference in OnClosed handles external dismissals cleanly.
type trayFlyoutController struct {
	openFn           func() trayFlyoutWindow
	nowFn            func() time.Time
	current          trayFlyoutWindow
	externalClosedAt time.Time
}

const trayDismissReopenGuard = 120 * time.Millisecond

func newTrayFlyoutController(openFn func() trayFlyoutWindow) *trayFlyoutController {
	return &trayFlyoutController{
		openFn: openFn,
		nowFn:  time.Now,
	}
}

// Toggle closes the open flyout, or creates and shows a fresh one anchored to
// the just-clicked tray icon.
func (c *trayFlyoutController) Toggle() {
	if c == nil {
		return
	}
	if c.current != nil {
		c.Close()
		return
	}
	if !c.externalClosedAt.IsZero() && c.nowFn().Sub(c.externalClosedAt) < trayDismissReopenGuard {
		return
	}
	if c.openFn == nil {
		return
	}
	fl := c.openFn()
	if fl == nil {
		return
	}
	c.current = fl
	fl.OnClosed(func() {
		if c.current == fl {
			c.current = nil
			c.externalClosedAt = c.nowFn()
		}
	})
}

// Close dismisses the flyout programmatically.
func (c *trayFlyoutController) Close() {
	if c == nil || c.current == nil {
		return
	}
	fl := c.current
	c.current = nil
	fl.Close()
}

// Invalidate requests a redraw when the tray flyout is currently open.
func (c *trayFlyoutController) Invalidate() {
	if c == nil || c.current == nil {
		return
	}
	c.current.Invalidate()
}
