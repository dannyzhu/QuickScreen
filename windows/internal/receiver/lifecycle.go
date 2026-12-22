package receiver

import "time"

type intent struct {
	want, paused bool
	host         string
	hwnd         uintptr
	lastCheck    time.Time
}

func (s *Service) SetSending(on bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if on == s.sending {
		return
	}
	s.sending = on
	if s.lan != nil {
		if on {
			s.lan.rx.Disconnect()
			s.clear()
		}
		s.updateLAN()
	}
}
func (s *Service) Suspend() {
	s.admin.close()
	s.mu.Lock()
	defer s.mu.Unlock()
	s.intent.paused = true
	s.stop()
}
func (s *Service) Resume() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.intent.paused = false
	if !s.intent.want || s.lan != nil {
		return nil
	}
	return s.start(s.intent.host, s.intent.hwnd)
}

// Rebind the advertised endpoint after DHCP or a network transition. A
// locked session never implicitly restarts, even during an address change.
func (s *Service) checkNetwork() {
	if !s.intent.want || s.intent.paused || s.intent.host != "" || time.Since(s.intent.lastCheck) < 3*time.Second {
		return
	}
	s.intent.lastCheck = time.Now()
	host := Address()
	if s.lan != nil && s.state.Host == host {
		return
	}
	s.stop()
	if e := s.start(host, s.intent.hwnd); e != nil {
		s.state.Warning = "网络变化，正在等待局域网恢复。"
	}
}

// Refresh lets a user explicitly retry without dropping active media,
// rotating the PIN, or enabling a disabled receiver.
func (s *Service) Refresh() {
	s.mu.Lock()
	defer s.mu.Unlock()
	if l := s.lan; l != nil {
		if l.air == nil {
			l.airHealth = airRecovery{}
		}
		s.syncProtocols()
	}
}
