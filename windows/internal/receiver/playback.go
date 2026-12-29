package receiver

import (
	"fmt"
	"math"
	"quickscreen/internal/player"
	"quickscreen/internal/remote"
	"strconv"
	"time"
)

type controls struct {
	phone                 *remote.Server
	hud                   player.HUD
	lastHUD               time.Time
	hudSource, hudDisplay string
	hudVideo              bool
}

func (l *listener) closeRemote() {
	if l.phone != nil {
		l.phone.Close()
		l.phone = nil
	}
}
func (s *Service) Remote() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	l := s.lan
	if l == nil || s.state.Source == "" || l.output == nil {
		return errInvalid
	}
	if l.phone != nil && l.phone.Active() {
		l.closeRemote()
		s.state.RemoteQR = ""
		return nil
	}
	l.closeRemote()
	var phone *remote.Server
	var err error
	phone, err = remote.Start(s.state.Host, func(action, value string) (remote.Status, error) {
		s.mu.Lock()
		defer s.mu.Unlock()
		if s.lan != l || phone != l.phone || s.state.Source == "" {
			return remote.Status{}, errInvalid
		}
		if e := s.control(action, value); e != nil {
			return remote.Status{}, e
		}
		if action == "end" {
			return remote.Status{}, nil
		}
		v := l.output.Status()
		var labels []string
		sub := -1
		for i, track := range v.Subtitles {
			labels = append(labels, track.Label)
			if track.ID == v.SubtitleID {
				sub = i
			}
		}
		result := remote.Status{Media: l.url, Playing: v.Playing, Muted: s.cfg.Muted, Aspect: s.cfg.Aspect, Volume: float64(s.cfg.Volume) / 100, Position: v.Position, Duration: v.Duration, Rate: v.Rate, Subtitles: labels, Subtitle: sub, Heights: v.Qualities, Height: v.QualityHeight}
		return result, nil
	})
	if err == nil {
		l.phone = phone
		s.state.RemoteQR = phone.URL()
	}
	return err
}

// A pending click belongs to the movie under the pointer, not the next cast.
func (s *Service) ToggleMovie(id uint64) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.state.PlaybackID != id || s.lan == nil || !s.lan.url || !s.state.Video {
		return nil
	}
	return s.control("toggle", "")
}

func (s *Service) Playback(action, value string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.control(action, value)
}
func (s *Service) control(action, value string) error {
	l := s.lan
	if l == nil || s.state.Source == "" || l.output == nil {
		return errInvalid
	}
	p := l.output
	switch action {
	case "status":
		return nil
	case "end":
		s.end()
		return nil
	case "mute":
		if !one(value, "true", "false") {
			return errInvalid
		}
		s.volume(s.cfg.Volume, value == "true")
		return nil
	case "aspect":
		if !one(value, "fit", "fill", "stretch") {
			return errInvalid
		}
		if e := p.Aspect(value); e != nil {
			return e
		}
		s.cfg.Aspect = value
		return nil
	case "pause":
		return p.Pause(true)
	case "resume":
		return p.Pause(false)
	case "toggle":
		return p.Pause(!p.Status().Paused)
	}
	f, e := strconv.ParseFloat(value, 64)
	if e != nil || math.IsNaN(f) || math.IsInf(f, 0) {
		return errInvalid
	}
	switch action {
	case "volume":
		if f < 0 || f > 1 {
			return errInvalid
		}
		s.volume(int(math.Round(f*100)), s.cfg.Muted)
		return nil
	case "rate":
		return p.Rate(f)
	case "seek":
		return p.Seek(f)
	case "skip":
		return p.Seek(max(0, p.Status().Position+f))
	case "height":
		return p.Quality(int(f))
	case "subtitle":
		i, err := strconv.Atoi(value)
		if err != nil {
			return errInvalid
		}
		if i == -1 {
			return p.Subtitle(0)
		}
		tracks := p.Status().Subtitles
		if i >= 0 && i < len(tracks) {
			return p.Subtitle(tracks[i].ID)
		}
	}
	return errInvalid
}
func (s *Service) Tick() State {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.checkNetwork()
	if l := s.lan; l != nil {
		if when := l.airHealth.retryAt; !when.IsZero() && !time.Now().Before(when) {
			s.syncProtocols()
		}
		if l.phone != nil {
			s.state.RemoteQR = l.phone.URL()
			if !l.phone.Active() {
				l.closeRemote()
			}
		}
		s.state.HasRemote = l.phone != nil
		if l.output != nil && s.state.Source != "" {
			v := l.output.Status()
			s.state.Media = v
			if !l.url && s.state.Source == "AirPlay" && v.PictureReady {
				l.mirrorReady = true
			}
			if l.url && v.Ended {
				if s.state.Source == "AirPlay" && !v.StartFailed {
					s.airStreamEnded()
				} else {
					s.end()
				}
				if v.StartFailed {
					s.state.Warning = "视频起播失败，请检查接收端网络或更换视频后重试。"
				}
			} else if l.url && l.air != nil && s.state.Source == "AirPlay" {
				rate := v.Rate
				if v.Paused {
					rate = 0
				}
				l.air.Update(v.Position, v.Duration, rate, v.Width > 0 || (v.Position > 0 && !v.Buffering), v.Buffering)
			}
		}
		s.state.OnDemand = l.url
		s.updateHUD(l)
	}
	return s.snapshot()
}

func (s *Service) updateHUD(l *listener) {
	if !s.cfg.Debug {
		if l.hudVideo && l.output != nil {
			l.output.OSD("")
		}
		l.hudVideo = false
		s.state.HUD = ""
		return
	}
	v := s.state
	if v.Mode == "" {
		v.Mode = s.cfg.DisplayMode
	}
	display := "—"
	if m := v.Current; m != nil {
		mode := map[string]string{"window": "窗口", "fullscreen": "全屏", "pip": "画中画"}[v.Mode]
		display = fmt.Sprintf("%d×%d@%dHz · %s", m.Width, m.Height, m.Hz, mode)
	}
	if s.state.HUD != "" && l.hudSource == v.Source && l.hudDisplay == display && l.hudVideo == v.Video && time.Since(l.lastHUD) < time.Second {
		return
	}
	l.lastHUD = time.Now()
	s.state.HUD = l.hud.Text(v.Media, v.Source, v.Host, display, l.rx.Stats())
	if v.Source == "AirPlay" && !l.url && v.Video && l.mirrorMode != "" {
		var w, h, f int
		if n, _ := fmt.Sscan(l.mirrorMode, &w, &h, &f); n == 3 {
			s.state.HUD += fmt.Sprintf("\n镜像协商  声明 %d×%d @%d fps", w, h, f)
			if l.mirrorRetry.fallback != "" {
				s.state.HUD += " · 兼容回退"
			}
			if v.Media.Width > 0 && v.Media.Height > 0 {
				s.state.HUD += fmt.Sprintf(" | 实收 %d×%d", v.Media.Width, v.Media.Height)
				if v.Media.SoftwareDecode && (max(v.Media.Width, v.Media.Height) > 3840 || min(v.Media.Width, v.Media.Height) > 2160) {
					s.state.HUD += " · 建议 4K 或 Direct 5K"
				}
			}
		}
	}
	if l.output != nil {
		if v.Video {
			l.output.OSD(s.state.HUD)
		} else if l.hudVideo {
			l.output.OSD("")
		}
	}
	l.hudSource, l.hudDisplay, l.hudVideo = v.Source, display, v.Video
}
