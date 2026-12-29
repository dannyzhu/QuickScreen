package player

import (
	"io"
	"sync"
	"time"
)

const maxQueuedFrames = 10

type frame struct {
	data []byte
	pts  uint32
}

// Stream provides the decoder with a cancellable, bounded Annex B source.
type Stream struct {
	mu               sync.Mutex
	signal           *sync.Cond
	writable         chan struct{}
	frames           []frame
	pending          []byte
	delimiter        []byte
	closed, needsKey bool
	dropped          uint64
	audioClock       func() (uint32, bool)
	mirror           bool
	lastPTS          uint32
	target           time.Time
}

func NewMirrorStream() *Stream {
	s := NewStream()
	s.mirror = true
	return s
}

func NewStream() *Stream { s := new(Stream); s.signal = sync.NewCond(&s.mu); return s }
func (s *Stream) Push(data []byte, pts uint32, key bool) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed || len(data) == 0 {
		return false
	}
	// Do not retain deltas that referenced discarded frames.
	if key {
		s.dropped += uint64(len(s.frames))
		s.frames = nil
		s.needsKey = false
	}
	if s.needsKey || len(s.frames) >= maxQueuedFrames {
		s.needsKey = true
		s.dropped++
		return false
	}
	unit := make([]byte, len(data)+len(s.delimiter))
	copy(unit, data)
	copy(unit[len(data):], s.delimiter)
	s.frames = append(s.frames, frame{unit, pts})
	s.signal.Signal()
	return true
}

// The single AirPlay producer pauses at capacity, before it can discard a
// reference frame. Direct has its own explicit keyframe request mechanism.
func (s *Stream) waitForRoom() <-chan struct{} {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed || len(s.frames) < maxQueuedFrames {
		return nil
	}
	if s.writable == nil {
		s.writable = make(chan struct{})
	}
	return s.writable
}

func (s *Stream) notifyRoom() {
	if s.writable != nil {
		close(s.writable)
		s.writable = nil
	}
}

func (s *Stream) Read(buf []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	waited := false
	for len(s.pending) == 0 {
		if s.closed {
			return 0, io.EOF
		}
		if len(s.frames) == 0 {
			s.signal.Wait()
			continue
		}
		// Annex B has no presentation times for mpv. Space early pictures
		// using the original sender clock, without delaying audio or Direct.
		if !waited && s.mirror {
			now := time.Now()
			pts := s.frames[0].pts
			delta := pts - s.lastPTS
			due := now
			if !s.target.IsZero() && delta > 0 && delta <= 100 {
				step := min(delta, 50)
				if len(s.frames) >= 3 {
					step = min(step, 16)
				} else if len(s.frames) == 2 {
					step = min(step, 24)
				}
				due = s.target.Add(time.Duration(step) * time.Millisecond)
				if due.Before(now.Add(-6 * time.Millisecond)) {
					due = now
				}
			}
			s.lastPTS, s.target = pts, due
			if due.After(now) {
				s.mu.Unlock()
				time.Sleep(time.Until(due))
				s.mu.Lock()
				waited = true
				continue
			}
		}
		if !waited && !s.mirror && len(s.frames) < 4 && s.audioClock != nil {
			if pts, ok := s.audioClock(); ok {
				if delta := int32(s.frames[0].pts - pts); delta > 12 && delta < 200 {
					s.mu.Unlock()
					time.Sleep(time.Duration(min(delta-12, 70)) * time.Millisecond)
					s.mu.Lock()
					waited = true
					continue
				}
			}
		}
		s.pending = s.frames[0].data
		s.frames[0] = frame{}
		s.frames = s.frames[1:]
		s.notifyRoom()
	}
	n := copy(buf, s.pending)
	s.pending = s.pending[n:]
	return n, nil
}
func (s *Stream) Close() {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.closed = true
	s.pending = nil
	s.frames = nil
	s.notifyRoom()
	s.signal.Broadcast()
}
func (s *Stream) Dropped() uint64 { s.mu.Lock(); defer s.mu.Unlock(); return s.dropped }
