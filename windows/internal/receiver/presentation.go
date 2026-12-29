package receiver

import (
	"fmt"
	"slices"
)

type Screen struct {
	ID            string `json:"id"`
	Width         int    `json:"width"`
	Height        int    `json:"height"`
	LogicalWidth  int    `json:"logicalWidth"`
	LogicalHeight int    `json:"logicalHeight"`
	Hz            int    `json:"hz"`
}
type Display struct {
	Current *Screen  `json:"current"`
	Choices []Screen `json:"choices"`
}

func (v State) DisplayState() Display {
	d := Display{Current: v.Current, Choices: []Screen{}}
	if v.AllowDisplaySelection {
		d.Choices = v.Screens[:min(32, len(v.Screens))]
	}
	return d
}
func (v State) Visible() bool {
	return v.Enabled && v.Current != nil && (v.Presentation == "standby" || v.Source != "" || v.Preview || v.AirHandoff)
}
func (v State) ScreenLabel(i int) string {
	d := v.Screens[i]
	return fmt.Sprintf("显示器 %d · %d×%d", i+1, d.Width, d.Height)
}
func (s *Service) SetScreens(screens []Screen, active string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if active == "" {
		active = s.autoScreen
	}
	if slices.Equal(s.state.Screens, screens) && s.autoScreen == active {
		return
	}
	s.autoScreen = active
	s.state.Screens = slices.Clone(screens)
	s.resolve()
	s.updateLAN()
}
func (s *Service) resolve() {
	key := s.cfg.OutputScreen
	if s.remoteScreen != "" && s.cfg.AllowDisplaySelection {
		key = s.remoteScreen
	}
	v := &s.state
	v.Current = nil
	for _, m := range v.Screens {
		if m.ID == key || key == "auto" && m.ID == s.autoScreen {
			v.Current = &m
			break
		}
	}
	if v.Current == nil && one(key, "auto", "primary") && len(v.Screens) > 0 {
		d := v.Screens[0]
		v.Current = &d
	}
}
func (s *Service) Show() {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.state.Enabled {
		s.state.Preview = true
		s.state.Focus++
	}
}
func (s *Service) Dismiss() error { return s.Configure(map[string]any{"presentation": "silent"}) }
func (s *Service) ToggleFullscreen() {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.snapshot().Mode == "fullscreen" {
		s.state.Mode = "window"
	} else {
		s.state.Mode = "fullscreen"
	}
}
func (s *Service) SetMode(mode string) {
	if one(mode, "window", "fullscreen", "pip") {
		s.mu.Lock()
		s.state.Mode = mode
		s.mu.Unlock()
	}
}

// MirrorMode is the offer for the next AirPlay /info request. Use the selected
// monitor's physical pixels even for a small, scaled or picture-in-picture window.
func (v State) MirrorMode() string {
	m := v.Current
	if m == nil || min(m.Width, m.Height) < 240 || max(m.Width, m.Height) > 32768 {
		return "1920 1080 30"
	}
	long, short := 3840, 2160
	switch v.AirPlayResolution {
	case "1080p":
		long, short = 1920, 1080
	case "2k":
		long, short = 2560, 1440
	case "5k":
		long, short = 5120, 2880
	}
	w, h := fitPixels(m, long, short)
	fps := 60
	if v.AirPlayFPS == "30" || m.Hz < 50 || (v.AirPlayFPS != "60" && (max(w, h) > 3840 || min(w, h) > 2160)) {
		fps = 30
	}
	return fmt.Sprintf("%d %d %d", w, h, fps)
}

func fitPixels(m *Screen, long, short int) (int, int) {
	scale := min(1.0, float64(long)/float64(max(m.Width, m.Height)), float64(short)/float64(min(m.Width, m.Height)))
	w, h := int(float64(m.Width)*scale)&^1, int(float64(m.Height)*scale)&^1
	if min(w, h) < 240 {
		return 1920, 1080
	}
	return w, h
}

// A failed mirror can reduce the next offer without rewriting saved settings.
// Seeing a frame even once rules out a startup failure for this session.
type mirrorRetry struct {
	screen                           Screen
	resolution, fps, fallback, offer string
}

func (r *mirrorRetry) next(v State) string {
	if v.Current == nil {
		return v.MirrorMode()
	}
	if r.screen != *v.Current || r.resolution != v.AirPlayResolution || r.fps != v.AirPlayFPS {
		*r = mirrorRetry{screen: *v.Current, resolution: v.AirPlayResolution, fps: v.AirPlayFPS}
	}
	if r.fallback != "" {
		v.AirPlayResolution = r.fallback
	}
	r.offer = v.MirrorMode()
	return r.offer
}
func (r *mirrorRetry) finish(keys int, ready bool) {
	if keys < 2 || ready {
		return
	}
	var w, h int
	if _, err := fmt.Sscan(r.offer, &w, &h); err != nil {
		return
	}
	if max(w, h) > 3840 || min(w, h) > 2160 {
		r.fallback = "4k"
	} else if max(w, h) > 1920 || min(w, h) > 1080 {
		r.fallback = "1080p"
	}
}
