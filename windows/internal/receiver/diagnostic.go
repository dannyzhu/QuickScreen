package receiver

import (
	"time"

	"quickscreen/internal/player"
)

// The Rust gate owns authentication, exclusivity and revocation. This worker
// only drains a permitted synthetic run. It cannot access the playback HWND.
func (l *listener) enableDecoder() {
	if l.decoderDone != nil || l.rx.AttachDiagnosticDecoder() != nil {
		return
	}
	stop, done := make(chan struct{}), make(chan struct{})
	l.decoderStop, l.decoderDone = stop, done
	go func() {
		defer close(done)
		var id uint64
		var p *player.Player
		var d *player.Diagnostic
		reset := func() {
			if p != nil {
				p.Close()
			}
			p, d = nil, nil
		}
		defer reset()
		buf := make([]byte, 1<<20)
		timer := time.NewTimer(0)
		defer timer.Stop()
		for {
			select {
			case <-stop:
				return
			case <-timer.C:
			}
			run, n := l.rx.PollDiagnostic(buf)
			if run != id || n == -1 || n == -2 {
				reset()
				id = 0
			}
			if n > 0 && id == 0 {
				id = run
				if out, err := player.Open(0); err == nil {
					p = out
					d = player.NewDiagnostic(p)
				}
			}
			wait := 80 * time.Millisecond
			if d != nil {
				if n > 0 && d.Submit(buf[:n]) != nil {
					reset()
				} else {
					if frames, us, hw, ok := d.Sample(); ok {
						l.rx.ReportDiagnostic(id, frames, us, hw)
					}
					wait = 3 * time.Millisecond
				}
			} else if run != 0 {
				wait = 10 * time.Millisecond
			}
			timer.Reset(wait)
		}
	}()
}
func (l *listener) disableDecoder() {
	if l.decoderDone == nil {
		return
	}
	close(l.decoderStop)
	<-l.decoderDone
	l.decoderStop, l.decoderDone = nil, nil
}
