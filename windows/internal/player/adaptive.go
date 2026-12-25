package player

import (
	"fmt"
	"math"
	"net/http"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"time"
)

var bandwidth = regexp.MustCompile(`[:,]BANDWIDTH=(\d+)`)
var codecs = regexp.MustCompile(`[:,]CODECS="([^"]+)"`)

type rendition struct {
	index, height, bps int
	codec, group       string
	url                *url.URL
}
type adaptive struct {
	timelines map[string]timeline
	delivery
	tracks   []rendition
	current  rendition
	excluded map[string]bool
	explicit bool
}

func parseRenditions(base *url.URL, lines []string) []rendition {
	var tracks []rendition
	for i, raw := range lines {
		line := strings.TrimSpace(raw)
		if !strings.HasPrefix(line, "#EXT-X-STREAM-INF:") || len(tracks) >= 128 {
			continue
		}
		size := resolution.FindStringSubmatch(line)
		if size == nil {
			continue
		}
		v := rendition{index: i}
		v.height, _ = strconv.Atoi(size[1])
		if v.height <= 0 || v.height > 8640 {
			continue
		}
		if b := bandwidth.FindStringSubmatch(line); b != nil {
			v.bps, _ = strconv.Atoi(b[1])
		}
		if a := audioGroup.FindStringSubmatch(line); a != nil {
			v.group = a[1]
		}
		if c := codecs.FindStringSubmatch(line); c != nil {
			for _, s := range strings.Split(c[1], ",") {
				switch strings.ToLower(strings.Split(strings.TrimSpace(s), ".")[0]) {
				case "avc1", "avc3":
					v.codec = "h264"
				case "hvc1", "hev1":
					v.codec = "hevc"
				case "vp9", "vp09":
					v.codec = "vp9"
				case "av01":
					v.codec = "av1"
				}
			}
		}
		for _, next := range lines[i+1:] {
			s := strings.TrimSpace(next)
			if s == "" {
				continue
			}
			if strings.HasPrefix(s, "#") || len(s) > 16384 || strings.Contains(s, "../") || strings.HasPrefix(s, "./") || strings.Contains(s, "/./") {
				break
			}
			u, e := base.Parse(s)
			if e == nil {
				v.url = u
				tracks = append(tracks, v)
			}
			break
		}
	}
	return tracks
}
func (v rendition) startRank() int {
	if v.height <= 1080 && v.bps <= 6000000 {
		if v.codec == "h264" || v.codec == "hevc" {
			return 3
		}
		return 2
	}
	return 1
}
func (p *Relay) choose(base *url.URL, lines []string) (rendition, error) {
	tracks := parseRenditions(base, lines)
	p.mu.Lock()
	defer p.mu.Unlock()
	p.tracks = tracks
	limit := p.height
	if limit > 0 && len(p.heights) > 0 {
		limit = max(limit, p.heights[len(p.heights)-1])
	}
	var pick rendition
	best := 0
	for _, v := range tracks {
		if !p.allowed(v.url) || p.excluded[v.url.String()] || (limit > 0 && v.height > limit) {
			continue
		}
		rank := 1
		if limit == 0 && !p.explicit {
			rank = v.startRank()
		}
		if rank > best || rank == best && v.height > pick.height {
			pick, best = v, rank
		}
	}
	if best == 0 {
		return pick, errSource
	}
	// A failed or withdrawn rendition can force a lower backup. Reflect
	// the actual choice in both menus and allow retrying the failed height.
	if limit > 0 {
		p.height = pick.height
	}
	p.current = pick
	return pick, nil
}

type delivery struct {
	master, firstByte, firstSegment, decoded, displayed time.Time
	fcup                                                int
	bps                                                 float64
	segments                                            int
}

func (p *Relay) fetch(req *http.Request) (*http.Response, error) {
	local := p.local && req.URL.Host == p.source.Host
	for i := 0; ; i++ {
		resp, e := p.client.Do(req)
		if e != nil {
			return nil, e
		}
		if !local || resp.StatusCode != 503 || i == 7 {
			if local && req.URL.String() == p.source.String() && resp.StatusCode == 200 {
				p.mu.Lock()
				if p.master.IsZero() {
					p.master = time.Now()
					p.fcup, _ = strconv.Atoi(resp.Header.Get("X-QuickScreen-FCUP-Ms"))
				}
				p.mu.Unlock()
			}
			return resp, nil
		}
		resp.Body.Close()
		select {
		case <-req.Context().Done():
			return nil, errSource
		case <-time.After(time.Duration(min(4, i+1)) * 90 * time.Millisecond):
		}
	}
}

func (p *Relay) observeSegment(start time.Time, n int64, complete bool) {
	if n < 8192 || !complete {
		return
	}
	elapsed := time.Since(start).Seconds()
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.firstSegment.IsZero() {
		p.firstSegment = time.Now()
	}
	p.segments++
	bps := float64(n) * 8 / max(0.001, elapsed)
	if p.bps == 0 {
		p.bps = bps
	} else {
		p.bps = p.bps*0.65 + bps*0.35
	}
}
func (p *Relay) Diagnostics(start time.Time) string {
	p.mu.Lock()
	defer p.mu.Unlock()
	ms := func(at time.Time) string {
		if at.IsZero() || at.Before(start) {
			return "—"
		}
		return strconv.FormatInt(at.Sub(start).Milliseconds(), 10) + " ms"
	}
	fcup := "—"
	if p.fcup > 0 && p.fcup < 600000 {
		fcup = fmt.Sprintf("%d ms", p.fcup)
	}
	rate := "—"
	if p.bps > 0 {
		rate = fmt.Sprintf("%.1f Mbps", p.bps/1e6)
	}
	return fmt.Sprintf("起播观测  FCUP %s | 本机清单 %s · 首包 %s · 首分片 %s\n播放观测  解码 %s · 视频输出 %s | 分片 %d · 拉取 %s", fcup, ms(p.master), ms(p.firstByte), ms(p.firstSegment), ms(p.decoded), ms(p.displayed), p.segments, rate)
}

// A second track is safe to attach only if it spans the same VOD timeline.
// Reject live windows, ad splices and format changes within a rendition.
type timeline struct {
	sequence, count int
	duration        float64
	first           [3]float64
}

func (p *Relay) recordTimeline(base *url.URL, lines []string) {
	var t timeline
	var end bool
	for _, line := range lines {
		line = strings.TrimSpace(line)
		switch {
		case line == "#EXT-X-ENDLIST":
			end = true
		case strings.HasPrefix(line, "#EXT-X-DISCONTINUITY"):
			return
		case strings.HasPrefix(line, "#EXT-X-MEDIA-SEQUENCE:"):
			n, e := strconv.Atoi(strings.TrimPrefix(line, "#EXT-X-MEDIA-SEQUENCE:"))
			if e != nil {
				return
			}
			t.sequence = n
		case strings.HasPrefix(line, "#EXTINF:"):
			raw, _, _ := strings.Cut(strings.TrimPrefix(line, "#EXTINF:"), ",")
			d, e := strconv.ParseFloat(raw, 64)
			if e != nil || !(d > 0 && d < 120) {
				return
			}
			if t.count < 3 {
				t.first[t.count] = d
			}
			t.duration += d
			t.count++
		}
	}
	if !end || t.count < 2 {
		return
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.timelines == nil {
		p.timelines = map[string]timeline{}
	}
	if len(p.timelines) < 128 {
		p.timelines[base.String()] = t
	}
}
func (p *Relay) sameTimeline(next rendition) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.current.url == nil {
		return false
	}
	a, b := p.timelines[p.current.url.String()], p.timelines[next.url.String()]
	if a.count == 0 || a.count != b.count || a.sequence != b.sequence || math.Abs(a.duration-b.duration) > 0.08 {
		return false
	}
	for i, t := range a.first {
		if math.Abs(t-b.first[i]) > 0.04 {
			return false
		}
	}
	return true
}
func (p *Relay) nextTrack(s Status, hw bool) rendition {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.current.url == nil || p.height != 0 || p.segments < 2 || p.timelines[p.current.url.String()].count == 0 {
		return rendition{}
	}
	var next rendition
	for _, v := range p.tracks {
		if v.height <= s.Height || v.height <= next.height || v.height > 2160 || v.bps <= 0 || float64(v.bps)*1.65*s.Rate > p.bps || p.excluded[v.url.String()] || !p.allowed(v.url) {
			continue
		}
		if p.current.group != v.group || v.codec == "" {
			continue
		}
		if !hw && (v.height > 1080 || v.codec != p.current.codec) {
			continue
		}
		if v.codec != p.current.codec && (v.codec == "av1" || p.current.group == "") {
			continue
		}
		next = v
	}
	return next
}

type handoff struct {
	track             rendition
	started, changed  time.Time
	prior, correction string
	position          float64
	done              bool
}

func (p *Player) observeMedia(s *Status, hw bool) {
	r := p.relay
	now := time.Now()
	if p.origin.IsZero() {
		p.origin = p.started
	}
	// Timestamps are observations at player polling cadence, not panel scanout.
	if s.Width > 0 {
		decoded := p.backend.get("video-out-params/w") != ""
		visible := p.backend.get("vo-configured") == "yes" && p.backend.get("time-pos") != ""
		r.mu.Lock()
		if decoded && r.decoded.IsZero() {
			r.decoded = now
		}
		if visible && r.displayed.IsZero() {
			r.displayed = now
		}
		r.mu.Unlock()
	}
	s.Details += "\n" + r.Diagnostics(p.origin)
	if !r.local || s.Ended || s.QualityHeight != 0 || p.up.done {
		return
	}
	m, ok := p.backend.(interface {
		engine
		invoke(bool, ...string) error
	})
	if !ok {
		return
	}
	if !p.up.changed.IsZero() {
		// Switching a decoder can briefly reset avsync to zero even before the
		// new track renders. Require sustained forward playback before committing.
		elapsed := now.Sub(p.up.changed)
		ready := s.Height == p.up.track.height && !s.Buffering && (hw || s.Height <= 1080) && s.Position > p.up.position+0.45 && math.Abs(number(m.get("avsync"))) < 0.08
		if ready || elapsed > 2*time.Second {
			p.finishChange()
			if !ready {
				m.set("vid", p.up.prior)
			}
		}
		return
	}
	if s.Paused || s.Buffering || s.Width == 0 || s.Position < 0.7 || s.Duration-s.Position < 4 || s.drops > 1 || number(m.get("demuxer-cache-duration")) < 1.75 || math.Abs(number(m.get("avsync"))) > 0.08 {
		return
	}
	if p.up.started.IsZero() {
		v := r.nextTrack(*s, hw)
		if v.url == nil {
			return
		}
		src, e := r.route(v.url)
		if e != nil {
			return
		}
		prior := m.get("current-tracks/video/id")
		if prior == "" {
			prior = m.get("vid")
		}
		if number(prior) < 1 {
			return
		}
		p.up = handoff{track: v, started: now, prior: prior}
		// mpv probes the candidate asynchronously. Leave the current decoder
		// and its audio and subtitle selections in place until probing succeeds.
		if e = m.invoke(true, "video-add", src, "auto", "qs-upgrade"); e != nil {
			p.up.done = true
		}
		return
	}
	if now.Sub(p.up.started) > 8*time.Second {
		p.up.done = true
		return
	}
	for i := 0; i < min(128, int(number(m.get("track-list/count")))); i++ {
		k := fmt.Sprintf("track-list/%d/", i)
		if m.get(k+"type") != "video" || m.get(k+"external") != "yes" || m.get(k+"title") != "qs-upgrade" {
			continue
		}
		if !r.sameTimeline(p.up.track) {
			p.up.done = true
			return
		}

		// Temporarily let mpv catch video up to the original audio clock.
		// Preserve the engine's own correction limit across stops and reloads.
		if mc := m.get("mc"); mc != "" && m.set("mc", "1") == nil {
			p.up.correction = mc
		}
		p.up.position = s.Position
		if e := m.set("vid", m.get(k+"id")); e != nil {
			p.finishChange()
			return
		}
		p.up.changed = now
		return
	}
}

// Give a failed opening at most two alternatives. Never retry normal EOF
// or reload the player to upgrade a working stream.
func (p *Relay) retryOpening() bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	if !p.local || p.current.url == nil || len(p.excluded) >= 2 {
		return false
	}
	if p.excluded == nil {
		p.excluded = make(map[string]bool)
	}
	p.excluded[p.current.url.String()] = true
	for _, v := range p.tracks {
		if (p.height == 0 || v.height <= p.height) && !p.excluded[v.url.String()] && p.allowed(v.url) {
			p.current = rendition{}
			return true
		}
	}
	return false
}

func (p *Player) finishChange() {
	if p.up.correction != "" {
		p.backend.set("mc", p.up.correction)
		p.up.correction = ""
	}
	p.up.done = true
}
