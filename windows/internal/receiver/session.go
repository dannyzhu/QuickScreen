package receiver

import (
	"errors"
	"fmt"
	"net"
	"quickscreen/internal/airplay"
	"quickscreen/internal/direct"
	"quickscreen/internal/dlna"
	"quickscreen/internal/player"
	"sync"
	"time"
)

type playback struct {
	controls
	output          *player.Player
	air             *airplay.Receiver
	airHealth       airRecovery
	mirrorMode      string
	mirrorRetry     mirrorRetry
	mirrorKeys      int
	mirrorReady     bool
	renderer        *dlna.Renderer
	active          *liveSession
	url             bool
	start           time.Time
	airHandoffUntil time.Time
}
type liveSession struct {
	id      string
	codec   string
	audio   bool
	done    chan struct{}
	workers sync.WaitGroup
}

func (l *listener) retire() {
	if a := l.active; a != nil {
		close(a.done)
		a.workers.Wait()
		l.active = nil
	}
}
func (s *Service) clear() {
	l := s.lan
	if l == nil {
		return
	}
	l.airHandoffUntil = time.Time{}
	l.retire()
	l.closeRemote()
	s.state.RemoteQR = ""
	s.state.HUD = ""
	s.state.HasRemote = false
	if l.output != nil {
		l.output.Stop()
	}
	if s.state.Source != "" {
		// The display mode belongs to the receiving computer, across senders.
		s.state.Preview = false
		if s.cfg.DynamicPin {
			l.pin = s.cfg.newPIN()
		}
	}
	l.url = false
	l.mirrorKeys, l.mirrorReady = 0, false
	s.state.Source = ""
	s.state.Video = false
	s.state.Media = player.Status{}
	s.remoteScreen = ""
	s.resolve()
}
func (s *Service) end() {
	s.finishSession()
	s.updateLAN()
}
func (s *Service) finishSession() {
	if s.lan == nil {
		return
	}
	if s.state.Source == "Direct" {
		s.lan.rx.Disconnect()
	}
	if s.state.Source == "AirPlay" && s.lan.air != nil {
		s.lan.air.Stop()
		s.lan.air = nil
	}
	s.clear()
}
func (s *Service) End() { s.mu.Lock(); defer s.mu.Unlock(); s.end() }
func (s *Service) readEvents(l *listener) {
	for {
		e, ok := l.rx.PollEvent(250)
		s.mu.Lock()
		if s.lan != l {
			s.mu.Unlock()
			return
		}
		if ok {
			s.directEvent(l, e)
		}
		s.mu.Unlock()
	}
}
func (s *Service) directEvent(l *listener, e direct.Event) {
	if e.Type == "session_started" {
		if s.sending || s.state.Current == nil {
			l.rx.Disconnect()
			return
		}
		if s.state.Source == "AirPlay" {
			s.finishSession()
		} else {
			s.clear()
		}
		s.state.Source = "Direct"
		s.state.Video = true
		l.active = &liveSession{id: e.SessionID, codec: e.Codec, audio: e.AudioEnabled}
		l.start = time.Now()
		l.startReaders()
		s.updateLAN()
		return
	}
	a := l.active
	if a == nil || e.SessionID != a.id {
		return
	}
	switch e.Type {
	case "session_ended":
		s.clear()
		s.updateLAN()
	case "grace_started":
		l.retire()
		if l.output != nil {
			l.output.Stop()
		}
		l.active = &liveSession{id: a.id, codec: a.codec, audio: a.audio, done: make(chan struct{})}
		s.state.Video = false
	case "session_resumed", "mode_switched", "audio_changed":
		l.retire()
		if e.Type == "audio_changed" {
			a.audio = e.Enabled
		}
		if e.Codec != "" {
			a.codec = e.Codec
		}
		l.active = &liveSession{id: a.id, codec: a.codec, audio: a.audio}
		if l.output != nil {
			l.output.Stop()
		}
		s.state.Video = true
		l.startReaders()
		l.rx.RequestKeyframe()
	case "select_display":
		if s.cfg.AllowDisplaySelection {
			for _, m := range s.snapshot().DisplayState().Choices {
				if m.ID == e.ID {
					s.remoteScreen = e.ID
					s.resolve()
					s.updateLAN()
					break
				}
			}
		}
	}
}

// The two pollers never wait on the UI, settings lock or each other's queue.
// Retire both before letting another source reuse the same output.
func (l *listener) startReaders() {
	a := l.active
	a.done = make(chan struct{})
	if l.output == nil {
		return
	}
	if a.audio {
		a.workers.Add(1)
		go func() {
			defer a.workers.Done()
			for {
				select {
				case <-a.done:
					return
				default:
				}
				if f, ok := l.rx.PollAudio(12); ok {
					l.output.Audio(f.Data, 48000, 2, f.PTS)
				}
			}
		}()
	}
	a.workers.Add(1)
	go func() {
		defer a.workers.Done()
		var units direct.AccessUnits
		var requested time.Time
		for {
			select {
			case <-a.done:
				return
			default:
			}
			f, ok := l.rx.PollVideo(15)
			if !ok {
				continue
			}
			if !units.Prepare(&f) {
				continue
			}
			if err := l.output.Video(f.Data, a.codec, f.PTS, f.Key); err != nil && time.Since(requested) > 300*time.Millisecond {
				l.rx.RequestKeyframe()
				requested = time.Now()
			}
		}
	}()
}
func (l *listener) shutdown() {
	l.disableDecoder()
	l.closeRemote()
	l.retire()
	if l.air != nil {
		l.air.Stop()
	}
	if l.renderer != nil {
		l.renderer.Stop()
	}
	if l.output != nil {
		l.output.Close()
	}
}

type airRecovery struct {
	attempts         int
	retryAt, started time.Time
	message          string
}

// Keep retry state on the listener so stop, suspend and network changes
// cannot resurrect an old service. A ready signal alone is not stability.
func (r *airRecovery) fail(reason string) {
	if !r.started.IsZero() && time.Since(r.started) >= 30*time.Second {
		r.attempts = 0
	}
	r.started = time.Time{}
	r.message = reason
	if r.attempts >= 3 {
		r.retryAt = time.Time{}
		r.message += "，请点击「刷新状态」重试。"
		return
	}
	r.retryAt = time.Now().Add(time.Second << r.attempts)
	r.attempts++
	r.message += fmt.Sprintf("，将自动重试（%d/3）。", r.attempts)
}
func (s *Service) syncProtocols() {
	l := s.lan
	if l == nil {
		return
	}
	eligible := !s.sending && l.pin == "" && l.output != nil && s.state.Current != nil && !net.ParseIP(s.state.Host).IsLoopback()
	health := &l.airHealth
	if !eligible || !s.cfg.AirPlay || one(s.state.Source, "Direct", "DLNA") && s.cfg.Policy == "lock" {
		*health = airRecovery{}
		if l.air != nil {
			l.air.Stop()
			l.air = nil
		}
	} else if l.air == nil && (health.message == "" || !health.retryAt.IsZero() && !time.Now().Before(health.retryAt)) {
		var a *airplay.Receiver
		var err error
		l.mirrorMode = l.mirrorRetry.next(s.snapshot())
		a, err = airplay.StartMirror(s.cfg.name(), l.id, s.state.Host, l.mirrorMode, func(e airplay.Event) {
			var room <-chan struct{}
			s.mu.Lock()
			if s.lan == l && l.air == a && a != nil {
				room = s.airEvent(l, e)
			}
			s.mu.Unlock()
			if room != nil {
				s.awaitMirrorDecoder(l, a, room)
			}
		})
		l.air = a
		if err != nil {
			health.fail(airplay.StartupMessage(err))
		} else {
			health.message = ""
			health.started = time.Now()
			health.retryAt = time.Time{}
		}
	}
	if l.air != nil && s.state.Source != "AirPlay" {
		if mode := l.mirrorRetry.next(s.snapshot()); mode != l.mirrorMode && l.air.SetMirrorMode(mode) == nil {
			l.mirrorMode = mode
		}
	}
	if !eligible || !s.cfg.DLNA {
		if l.renderer != nil {
			l.renderer.Stop()
			l.renderer = nil
		}
	} else if l.renderer == nil {
		var d *dlna.Renderer
		d, _ = dlna.Start(s.state.Host, s.cfg.name(), l.id, func(c dlna.Command) (dlna.State, error) {
			s.mu.Lock()
			defer s.mu.Unlock()
			if s.lan != l || l.renderer != d || d == nil {
				return dlna.State{}, errInvalid
			}
			return s.dlnaEvent(l, c)
		})
		l.renderer = d
	}
	s.state.AirReady = l.air != nil && l.air.Port() != 0
	s.state.DLNAReady = l.renderer != nil
}

var errBusy = errors.New("当前会话已锁定")

func (s *Service) take(l *listener, source string) error {
	if s.sending || l.pin != "" || s.state.Current == nil {
		return errBusy
	}
	if s.state.Source == source {
		return nil
	}
	if s.state.Source != "" {
		if s.cfg.Policy == "lock" {
			return errBusy
		}
		if s.state.Source == "Direct" {
			l.rx.Preempt(source)
		}
		if s.state.Source == "AirPlay" {
			l.air.Stop()
			l.air = nil
		}
		s.clear()
	}
	l.airHandoffUntil = time.Time{}
	l.start = time.Now()
	s.state.Source = source
	s.state.Warning = ""
	s.updateLAN()
	return nil
}

// Only the helper producing this stream waits. A stop or preemption closes
// the stream and wakes the reader without waiting on the receiver lock.
func (s *Service) awaitMirrorDecoder(l *listener, a *airplay.Receiver, room <-chan struct{}) {
	select {
	case <-room:
		return
	case <-time.After(3 * time.Second):
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.lan != l || l.air != a || s.state.Source != "AirPlay" {
		return
	}
	select {
	case <-room: // The decoder made progress while we acquired the lock.
		return
	default:
		s.state.Warning = "AirPlay 镜像解码超时，请重新连接。"
		s.end()
	}
}

// iOS can stop one stream just before sending the next. Drop the media
// immediately, keeping only the empty fullscreen or PiP window through this gap.
func (s *Service) airStreamEnded() {
	l := s.lan
	if !l.url && s.state.Video && time.Since(l.start) > 2*time.Second {
		l.mirrorRetry.finish(l.mirrorKeys, l.mirrorReady || s.state.Media.PictureReady)
	}
	hold := s.state.Video && s.cfg.Presentation == "silent" && s.snapshot().Mode != "window"
	s.clear()
	if hold {
		s.lan.airHandoffUntil = time.Now().Add(1200 * time.Millisecond)
	}
	s.updateLAN()
}

func (s *Service) airEvent(l *listener, e airplay.Event) <-chan struct{} {
	p := l.output
	if e.Kind == "exit" {
		l.air.Stop()
		l.air = nil
		s.state.AirReady = false
		if s.state.Source == "AirPlay" {
			s.clear()
		}
		l.airHealth.fail(fmt.Sprintf("AirPlay 接收组件退出（0x%08X）", e.ExitCode))
		s.updateLAN()
		return nil
	}
	if one(e.Kind, "h264", "hevc", "pcm", "url") {
		if s.take(l, "AirPlay") != nil {
			return nil
		}
	}
	if s.state.Source != "AirPlay" {
		return nil
	}
	switch e.Kind {
	case "h264", "hevc":
		if e.Key {
			l.mirrorKeys++
		}
		room, err := p.MirrorVideo(e.Data, e.Kind, e.PTS, e.Key)
		if err != nil {
			if !errors.Is(err, player.ErrNeedKey) {
				s.state.Warning = "无法打开 AirPlay 镜像视频，请重新连接。"
				s.end()
			}
			return nil
		}
		s.state.Video = true
		return room
	case "pcm":
		p.Audio(e.Data, 44100, 2, e.PTS)
	case "url":
		l.closeRemote()
		s.state.RemoteQR = ""
		var err error
		if l.air.LocalPlaylist(e.URL) {
			err = p.PlayLocalPlaylistAt(e.URL, e.Value)
		} else {
			err = p.Play(e.URL)
		}
		if err != nil {
			s.state.Warning = "无法打开投屏媒体。"
			s.clear()
			s.updateLAN()
			return nil
		}
		l.url = true
		s.state.PlaybackID++
		s.state.Video = true
	case "volume":
		s.volume(int(e.Value*100), s.cfg.Muted)
	case "seek":
		p.Seek(e.Value)
	case "rate":
		p.Pause(e.Value == 0)
		if e.Value > 0 {
			p.Rate(e.Value)
		}
	case "end":
		s.airStreamEnded()
	}
	return nil
}
func (s *Service) volume(n int, mute bool) {
	s.cfg.Volume = max(0, min(n, 100))
	s.cfg.Muted = mute
	s.lan.output.Volume(s.cfg.Volume, mute)
}
func (s *Service) dlnaEvent(l *listener, c dlna.Command) (dlna.State, error) {
	var d dlna.State
	var err error
	p := l.output
	if c.Action == "play" {
		if err = s.take(l, "DLNA"); err != nil {
			return d, err
		}
		l.closeRemote()
		s.state.RemoteQR = ""
		if err = p.Play(c.URL); err != nil {
			s.clear()
			s.updateLAN()
			return d, err
		}
		l.url = true
		s.state.PlaybackID++
		s.state.Video = true
	} else if s.state.Source == "DLNA" {
		switch c.Action {
		case "stop":
			s.clear()
			s.updateLAN()
		case "pause":
			err = p.Pause(true)
		case "resume":
			err = p.Pause(false)
			if c.Value > 0 {
				p.Rate(c.Value)
			}
		case "seek":
			err = p.Seek(c.Value)
		case "volume":
			s.volume(int(c.Value), s.cfg.Muted)
		case "mute":
			s.volume(s.cfg.Volume, c.Value != 0)
		}
	} else if c.Action != "status" {
		return d, errBusy
	}
	if s.state.Source == "DLNA" {
		v := p.Status()
		d.Playing, d.Paused, d.Position, d.Duration = v.Playing, v.Paused, v.Position, v.Duration
	}
	d.Volume, d.Muted = s.cfg.Volume, s.cfg.Muted
	d.AllowTakeover = s.cfg.Policy != "lock"
	return d, err
}
