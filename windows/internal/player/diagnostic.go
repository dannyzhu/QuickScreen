package player

import (
	"math"
	"strconv"
	"time"
)

// Diagnostic consumes the authorized 30 Hz preflight on a dedicated null
// output. Count distinct decoded pictures only, never accepted input bytes.
type Diagnostic struct {
	player *Player
	sent   []time.Time
	last   int
	count  uint32
	total  uint64
}

func NewDiagnostic(p *Player) *Diagnostic { return &Diagnostic{player: p, last: -1} }
func (d *Diagnostic) Submit(frame []byte) error {
	if len(d.sent) >= 60 {
		return errSource
	}
	i := len(d.sent)
	d.sent = append(d.sent, time.Now())
	if i > 0 {
		frame = append(frame[:len(frame):len(frame)], 0, 0, 0, 1, 9, 240)
	}
	return d.player.Video(frame, "h264", uint32(i*1000/30), i == 0)
}
func (d *Diagnostic) Sample() (uint32, uint64, int, bool) {
	if d.last+1 >= len(d.sent) {
		return 0, 0, -1, false
	}
	p := d.player
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.backend == nil {
		return 0, 0, -1, false
	}
	pts, err := strconv.ParseFloat(p.backend.get("time-pos"), 64)
	i := int(math.Round(pts * 30))
	if err != nil || i <= d.last || i >= len(d.sent) || number(p.backend.get("width")) <= 0 {
		return 0, 0, -1, false
	}
	d.last = i
	d.count++
	d.total += uint64(time.Since(d.sent[i]).Microseconds())
	hw := 1
	switch p.backend.get("hwdec-current") {
	case "":
		hw = -1
	case "no":
		hw = 0
	}
	return d.count, d.total, hw, true
}
