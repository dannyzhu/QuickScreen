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
