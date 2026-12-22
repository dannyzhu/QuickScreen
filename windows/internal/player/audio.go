package player

import (
	"encoding/binary"
	"math"
	"sync"
	"time"
)

type AudioStats struct {
	BufferedMS, TargetMS           int
	FasterMS, TrimmedMS, Underruns uint64
	JitterMS                       float64
}

// Jitter is downstream of Direct's datagram reorder and Opus decoder. Use
// elapsed sample time, not the display cadence, as the playback clock.
type Jitter struct {
	mu           sync.Mutex
	rate, stride int
	fifo         []byte
	active       bool
	headPTS      uint32
	last         time.Time
	lastDuration float64
	catchup      int
	gain         float64
	stats        AudioStats
}

func NewJitter(rate, channels int) *Jitter {
	return &Jitter{rate: rate, stride: channels * 2, stats: AudioStats{TargetMS: 40}}
}
func (j *Jitter) Stats() AudioStats { j.mu.Lock(); defer j.mu.Unlock(); return j.stats }
func (j *Jitter) Push(pcm []byte, pts uint32, at time.Time) {
	j.mu.Lock()
	defer j.mu.Unlock()
	if j.rate < 8000 || j.stride < 2 || len(pcm) == 0 || len(pcm)%j.stride != 0 || len(pcm) > j.rate*j.stride {
		return
	}
	elapsed := at.Sub(j.last).Seconds() * 1000
	if !j.last.IsZero() && elapsed < 500 {
		diff := math.Abs(elapsed - j.lastDuration)
		j.stats.JitterMS += (diff - j.stats.JitterMS) / 16
		wanted := min(120, 40+10*int(j.stats.JitterMS*3/10))
		if diff > 25 {
			wanted = max(wanted, min(120, 40+int(diff)))
		}
		if wanted > j.stats.TargetMS {
			j.stats.TargetMS = wanted
		} else if wanted < j.stats.TargetMS && elapsed >= j.lastDuration*0.9 {
			j.stats.TargetMS--
		}
	}
	j.last = at
	j.lastDuration = 1000 * float64(len(pcm)/j.stride) / float64(j.rate)
	j.fifo = append(j.fifo, pcm...)
	capBytes := j.rate * 320 / 1000 * j.stride
	if len(j.fifo) > capBytes {
		j.stats.TrimmedMS += uint64((len(j.fifo) - capBytes) / j.stride * 1000 / j.rate)
		j.fifo = j.fifo[len(j.fifo)-capBytes:]
		j.gain = 0
	}
	j.stats.BufferedMS = len(j.fifo) / j.stride * 1000 / j.rate
	j.headPTS = pts + uint32(j.lastDuration) - uint32(j.stats.BufferedMS)
}

// Pull emits a 10 ms block. Soft acceleration consumes excess samples with
// linear interpolation, preserving continuity between adjacent blocks.
func (j *Jitter) Pull(gain int) ([]byte, uint32) {
	j.mu.Lock()
	defer j.mu.Unlock()
	if !j.active && j.stats.BufferedMS < j.stats.TargetMS {
		return nil, 0
	}
	n := j.rate / 100
	if len(j.fifo) < n*j.stride {
		if j.active {
			j.stats.Underruns++
			j.stats.TargetMS = min(120, j.stats.TargetMS+10)
		}
		j.active = false
		j.gain = 0
		return nil, 0
	}
	j.active = true
	extra := min(6, max(j.stats.BufferedMS-j.stats.TargetMS-25, 0)/24)
	take := n + n*extra/100
	j.catchup += take - n
	j.stats.FasterMS = uint64(j.catchup) * 1000 / uint64(j.rate)
	out := make([]byte, n*j.stride)
	target := float64(max(0, min(gain, 100))) / 100
	start := j.gain
	for i := range n {
		a := i * take / n
		f := float64(i*take%n) / float64(n)
		g := start + (target-start)*min(1, float64(i+1)/float64(n/2))
		if len(j.fifo) == take*j.stride {
			g *= min(1, float64(n-1-i)/float64(n/5))
		}
		for ch := 0; ch < j.stride; ch += 2 {
			l := int16(binary.LittleEndian.Uint16(j.fifo[a*j.stride+ch:]))
			r := int16(binary.LittleEndian.Uint16(j.fifo[min(take-1, a+1)*j.stride+ch:]))
			sample := int16((float64(l)*(1-f) + float64(r)*f) * g)
			binary.LittleEndian.PutUint16(out[i*j.stride+ch:], uint16(sample))
		}
	}
	j.gain = target
	if len(j.fifo) == take*j.stride {
		j.gain = 0
	}
	j.fifo = j.fifo[take*j.stride:]
	pts := j.headPTS
	j.stats.BufferedMS = len(j.fifo) / j.stride * 1000 / j.rate
	j.headPTS += uint32(take * 1000 / j.rate)
	return out, pts
}
