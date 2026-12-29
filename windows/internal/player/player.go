package player

import (
	"errors"
	"fmt"
	"math"
	"net/url"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	"quickscreen/internal/hud"
)

var errStopped = errors.New("播放器已关闭")
var errPlayer = errors.New("无法启动或控制 Windows 媒体播放器")
var ErrNeedKey = errors.New("等待新关键帧")

type Track struct {
	ID    int
	Label string
}
type Status struct {
	PictureReady                      bool
	SoftwareDecode                    bool
	drops                             float64
	mediaGrade                        string
	Position, Duration, Rate, FPS     float64
	Width, Height                     int
	Codec, Details                    string
	Paused, Buffering, Playing, Ended bool
	StartFailed                       bool
	Subtitles                         []Track
	Qualities                         []int
	SubtitleID, QualityHeight         int
	FixedTracks                       bool
}
type engine interface {
	command(...string) error
	get(string) string
	set(string, string) error
	register(*Stream) (string, func(), error)
	destroy()
}
type sound interface {
	push([]byte, uint32)
	gain(int)
	stats() AudioStats
	clock() (uint32, bool)
	stop()
}
type Player struct {
	up               handoff
	resume           float64
	origin           time.Time
	overlay          bool
	pauseWidth       int
	pauseHeight      int
	subtitleBottomDp int
	subtitlePosition string
	mu               sync.Mutex
	backend          engine
	relay            *Relay
	live             *Stream
	unregister       func()
	codec            string
	rate             float64
	started          time.Time
	seen             bool
	mediaReady       bool
	pictureReady     bool
	audioMu          sync.Mutex
	audio            sound
	volume           int
	muted, closed    bool
	rateHz, channels int
}

func Open(hwnd uintptr) (*Player, error) {
	be, e := newEngine(hwnd)
	if e != nil {
		return nil, e
	}
	return &Player{backend: be, volume: 100, rate: 1}, nil
}
func (p *Player) Audio(pcm []byte, rate, channels int, pts uint32) error {
	p.audioMu.Lock()
	defer p.audioMu.Unlock()
	if p.closed {
		return errStopped
	}
	if rate < 8000 || rate > 96000 || rate%100 != 0 || channels < 1 || channels > 2 || len(pcm) == 0 || len(pcm)%(channels*2) != 0 || len(pcm) > rate*channels*2 {
		return errSource
	}
	if p.audio == nil || rate != p.rateHz || channels != p.channels {
		if p.audio != nil {
			p.audio.stop()
			p.audio = nil
		}
		a, e := newSound(rate, channels)
		if e != nil {
			return e
		}
		p.audio = a
		p.rateHz = rate
		p.channels = channels
		p.applyGain()
	}
	p.audio.push(pcm, pts)
	return nil
}
func (p *Player) clock() (uint32, bool) {
	p.audioMu.Lock()
	defer p.audioMu.Unlock()
	if p.audio == nil {
		return 0, false
	}
	return p.audio.clock()
}
func (p *Player) Video(data []byte, codec string, pts uint32, key bool) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.video(data, codec, pts, key, false)
}

// MirrorVideo returns a signal when the producer must wait before submitting
// another frame. Never wait while holding the player or receiver lock.
func (p *Player) MirrorVideo(data []byte, codec string, pts uint32, key bool) (<-chan struct{}, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if err := p.video(data, codec, pts, key, true); err != nil {
		return nil, err
	}
	return p.live.waitForRoom(), nil
}

func (p *Player) video(data []byte, codec string, pts uint32, key, mirror bool) error {
	codec = strings.ToLower(strings.ReplaceAll(codec, ".", ""))
	if codec == "h265" {
		codec = "hevc"
	}
	if (codec != "hevc" && codec != "h264") || len(data) == 0 || len(data) > 16<<20 {
		return errSource
	}
	if p.backend == nil {
		return errStopped
	}
	if p.live == nil || p.codec != codec {
		if !key {
			return ErrNeedKey
		}
		p.stopVideo()
		var s *Stream
		if mirror {
			s = NewMirrorStream()
		} else {
			s = NewStream()
			s.audioClock = p.clock
		}
		src, unreg, e := p.backend.register(s)
		if e != nil {
			return e
		}
		p.live = s
		p.unregister = unreg
		p.codec = codec
		// A mirror can go still after any picture. End each access unit
		// explicitly so the parser does not wait for the next screen change.
		s.delimiter = []byte{0, 0, 0, 1, 9, 0xf0}
		if codec == "hevc" {
			s.delimiter = []byte{0, 0, 0, 1, 70, 1, 0x50}
		}
		s.Push(data, pts, key)
		if !mirror {
			s.delimiter = nil
		}
		opts := "demuxer=lavf,demuxer-lavf-format=" + codec + ",demuxer-lavf-probesize=32,demuxer-lavf-analyzeduration=0,cache=no,demuxer-readahead-secs=0,untimed=yes,vd-lavc-threads=1,vd-lavc-o=flags=+low_delay,audio=no"
		if mirror {
			// Copy-back hardware decoders can retain several pictures even
			// with low_delay. Use native D3D11 surfaces or software fallback.
			opts += ",hwdec=d3d11va"
		}
		if e := p.backend.command("loadfile", src, "replace", "-1", opts); e != nil {
			p.stopVideo()
			return e
		}
		p.started = time.Now()
		return nil
	}
	if !p.live.Push(data, pts, key) {
		return ErrNeedKey
	}
	return nil
}
func (p *Player) Play(raw string) error              { return p.play(raw, false, 0) }
func (p *Player) PlayLocalPlaylist(raw string) error { return p.PlayLocalPlaylistAt(raw, 0) }
func (p *Player) PlayLocalPlaylistAt(raw string, start float64) error {
	if start < 0 || start > 1e7 || math.IsNaN(start) {
		return errSource
	}
	return p.play(raw, true, start)
}
func (p *Player) play(raw string, local bool, start float64) error {
	u, err := url.Parse(raw)
	if err != nil {
		return errSource
	}
	r, err := NewRelay(u, local)
	if err != nil {
		return err
	}
	return p.playRelayAt(r, start)
}

// PlayRelay takes ownership of a fresh per-session media relay.
func (p *Player) PlayRelay(r *Relay) error { return p.playRelayAt(r, 0) }
func (p *Player) playRelayAt(r *Relay, start float64) error {
	if r == nil || r.server == nil {
		return errSource
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.backend == nil {
		r.Close()
		return errStopped
	}
	p.stopAudio()
	p.stopVideo()
	p.origin = time.Now()
	p.relay = r
	if err := p.load(start); err != nil {
		p.stopVideo()
		return err
	}
	return nil
}
func (p *Player) load(pos float64) error {
	p.finishChange()
	opts := "demuxer=lavf"
	if pos > 0 {
		opts += fmt.Sprintf(",start=%.3f", pos)
	}
	if err := p.backend.command("loadfile", p.relay.URL(), "replace", "-1", opts); err != nil {
		return err
	}
	p.up = handoff{}
	p.resume = pos
	p.started = time.Now()
	p.seen = false
	p.mediaReady = false
	return nil
}
func (p *Player) stopAudio() {
	p.audioMu.Lock()
	defer p.audioMu.Unlock()
	if p.audio != nil {
		p.audio.stop()
		p.audio = nil
	}
}
func (p *Player) stopVideo() {
	if p.backend == nil {
		return
	}
	p.finishChange()
	p.up = handoff{}
	p.syncPauseButton(false)
	if p.overlay {
		p.clearOverlay()
	}
	if p.live != nil {
		p.live.Close()
		p.unregister()
		p.live = nil
	}
	if p.relay != nil {
		p.relay.Close()
		p.relay = nil
	}
	if !p.started.IsZero() {
		p.backend.command("stop")
		p.backend.set("pause", "no")
		p.backend.set("speed", "1")
		p.backend.set("sid", "no")
	}
	p.codec = ""
	p.rate = 1
	p.started = time.Time{}
	p.seen = false
	p.pictureReady = false
}
func (p *Player) Stop() { p.mu.Lock(); defer p.mu.Unlock(); p.stopAudio(); p.stopVideo() }
func (p *Player) Close() {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.backend == nil {
		return
	}
	p.audioMu.Lock()
	p.closed = true
	p.audioMu.Unlock()
	p.stopAudio()
	p.stopVideo()
	p.backend.destroy()
	p.backend = nil
}
func (p *Player) applyGain() {
	if p.audio != nil {
		v := p.volume
		if p.muted {
			v = 0
		}
		p.audio.gain(v)
	}
}
func yn(b bool) string {
	if b {
		return "yes"
	}
	return "no"
}
func (p *Player) Volume(percent int, muted bool) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.backend == nil {
		return errStopped
	}
	if percent < 0 || percent > 100 {
		return errSource
	}
	p.audioMu.Lock()
	p.volume = percent
	p.muted = muted
	p.applyGain()
	p.audioMu.Unlock()
	if e := p.backend.set("mute", yn(muted)); e != nil {
		return e
	}
	return p.backend.set("volume", strconv.Itoa(percent))
}
func (p *Player) Pause(paused bool) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.relay == nil {
		return errStopped
	}
	if err := p.backend.set("pause", yn(paused)); err != nil {
		return err
	}
	p.syncPauseButton(paused && p.pictureReady)
	return nil
}

// Overlay 1 is the diagnostic panel. Overlay 2 belongs only to the movie.
// Retry on the next status tick if mpv has not sized its video output yet.
func (p *Player) syncPauseButton(show bool) {
	if !show {
		if p.pauseWidth > 0 && p.backend.command("osd-overlay", "2", "none", "") == nil {
			p.pauseWidth, p.pauseHeight = 0, 0
		}
		return
	}
	w, h := int(number(p.backend.get("osd-width"))), int(number(p.backend.get("osd-height")))
	if w <= 0 || h <= 0 || (p.pauseWidth == w && p.pauseHeight == h) {
		return
	}
	if p.backend.command("osd-overlay", "2", "ass-events", hud.PlayButton(w, h), strconv.Itoa(w), strconv.Itoa(h)) == nil {
		p.pauseWidth, p.pauseHeight = w, h
	}
}
func (p *Player) Seek(seconds float64) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.relay == nil {
		return errStopped
	}
	if math.IsNaN(seconds) || seconds < 0 || seconds > 1e7 {
		return errSource
	}
	return p.backend.command("seek", fmt.Sprintf("%.3f", seconds), "absolute+exact")
}
func (p *Player) Rate(rate float64) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.relay == nil {
		return errStopped
	}
	switch rate {
	case 1, 1.25, 1.5, 1.75, 2:
	default:
		return errSource
	}
	if err := p.backend.set("speed", fmt.Sprint(rate)); err != nil {
		return err
	}
	p.rate = rate
	return nil
}
func (p *Player) Subtitle(id int) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.relay == nil {
		return errStopped
	}
	if id <= 0 {
		return p.backend.set("sid", "no")
	}
	return p.backend.set("sid", strconv.Itoa(id))
}
func (p *Player) SubtitleStyle(font string, size int, effect string, bottomDp int) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.backend == nil {
		return errStopped
	}
	fonts := map[string]string{"auto": "sans-serif", "sans": "Arial", "mono": "Consolas", "serif": "Times New Roman"}
	face := fonts[font]
	if face == "" || size < 50 || size > 200 || bottomDp < 0 || bottomDp > 100 {
		return errSource
	}
	edge, shadow, bg := "2", "0", "#00000000"
	switch effect {
	case "none":
		edge = "0"
	case "shadow":
		shadow = "3"
	case "outline":
		edge = "4"
	case "background":
		bg = "#99000000"
	case "default":
	default:
		return errSource
	}
	for k, v := range map[string]string{"sub-margin-y": "0", "sub-use-margins": "yes", "sub-font": face, "sub-scale": fmt.Sprint(float64(size) / 100), "sub-outline-size": edge, "sub-shadow-offset": shadow, "sub-back-color": bg} {
		if err := p.backend.set(k, v); err != nil {
			return err
		}
	}
	p.subtitleBottomDp = bottomDp
	p.subtitlePosition = ""
	return p.syncSubtitlePosition()
}

// libmpv's integer margins scale with its reference canvas. Use the fractional
// position of the bottom edge so even a one-DIP step survives a resize.
func (p *Player) syncSubtitlePosition() error {
	height := number(p.backend.get("osd-height"))
	if height <= 0 {
		return nil // the video surface isn't ready yet
	}
	scale := number(p.backend.get("display-hidpi-scale"))
	if scale <= 0 {
		scale = 1
	}
	pos := max(0, 100-float64(p.subtitleBottomDp)*scale*100/height)
	value := strconv.FormatFloat(pos, 'f', 6, 64)
	if p.subtitlePosition == value {
		return nil
	}
	if err := p.backend.set("sub-pos", value); err != nil {
		return err
	}
	p.subtitlePosition = value
	return nil
}

func (p *Player) Aspect(mode string) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.backend == nil {
		return errStopped
	}
	if mode != "fit" && mode != "fill" && mode != "stretch" {
		return errSource
	}
	if err := p.backend.set("keepaspect", yn(mode != "stretch")); err != nil {
		return err
	}
	if mode == "fill" {
		return p.backend.set("panscan", "1")
	}
	return p.backend.set("panscan", "0")
}
func (p *Player) clearOverlay() error {
	if err := p.backend.command("osd-overlay", "1", "none", ""); err != nil {
		return err
	}
	p.overlay = false
	return nil
}
func (p *Player) OSD(text string) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.backend == nil {
		return errStopped
	}
	if len(text) > 8192 || strings.ContainsRune(text, 0) {
		return errSource
	}
	if strings.TrimSpace(text) == "" {
		return p.clearOverlay()
	}
	w := float32(number(p.backend.get("osd-width")))
	h := float32(number(p.backend.get("osd-height")))
	data, res := hud.Layout(text).ASS(w, h)
	if err := p.backend.command("osd-overlay", "1", "ass-events", data, "0", strconv.Itoa(res)); err != nil {
		return err
	}
	p.overlay = true
	return nil
}
func (p *Player) Quality(height int) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.relay == nil {
		return errStopped
	}
	if height < 0 || height > 8640 || (height != 0 && !slices.Contains(p.relay.Qualities(), height)) {
		return errSource
	}
	previous := p.relay.selectedHeight()
	if height == previous {
		return nil
	}
	pos := number(p.backend.get("time-pos"))
	if !p.mediaReady && pos == 0 {
		pos = p.resume
	}
	p.relay.Limit(height)
	if err := p.load(pos); err != nil {
		p.relay.Limit(previous)
		return err
	}
	return nil
}
func number(s string) float64 {
	f, _ := strconv.ParseFloat(s, 64)
	if math.IsNaN(f) || math.IsInf(f, 0) {
		return 0
	}
	return f
}
func (p *Player) Status() Status {
	p.mu.Lock()
	defer p.mu.Unlock()
	var s Status
	if p.backend == nil {
		return s
	}
	p.audioMu.Lock()
	if p.audio != nil {
		st := p.audio.stats()
		s.Playing = true
		s.Details = fmt.Sprintf("音频输出  %d Hz · %d 声道 · 缓冲 %d / %d ms · 抖动 %.1f ms\n音频恢复  欠载 %d · 加速 %d ms · 裁剪 %d ms", p.rateHz, p.channels, st.BufferedMS, st.TargetMS, st.JitterMS, st.Underruns, st.FasterMS, st.TrimmedMS)
	}
	p.audioMu.Unlock()
	if p.started.IsZero() {
		return s
	}
	get := p.backend.get
	idle := get("idle-active") == "yes"
	if !idle {
		p.seen = true
	}
	idleTimeout := 12 * time.Second
	if p.relay != nil && p.relay.local {
		idleTimeout = 1500 * time.Millisecond
	}
	s.Ended = idle && (p.seen || time.Since(p.started) > idleTimeout)
	s.Paused = get("pause") == "yes"
	s.Buffering = !s.Ended && (idle || get("paused-for-cache") == "yes")
	s.Playing = !s.Ended && !s.Paused
	position := get("time-pos")
	s.Position = number(position)
	s.Duration = number(get("duration"))
	s.Rate = p.rate
	s.Width = int(number(get("width")))
	s.Height = int(number(get("height")))
	// A resume position and decoded dimensions can precede video output.
	// Keep the last picture across seeks and quality changes.
	if !p.pictureReady && !idle && s.Width > 0 && position != "" && get("vo-configured") == "yes" {
		p.pictureReady = true
	}
	s.PictureReady = p.pictureReady
	p.syncPauseButton(p.relay != nil && s.PictureReady && s.Paused && !s.Ended)
	s.Codec = get("video-format")
	s.FPS = number(get("estimated-vf-fps"))
	if s.FPS == 0 {
		s.FPS = number(get("container-fps"))
	}
	decoder := get("hwdec-current")
	if decoder == "" || decoder == "no" {
		decoder = "软件"
	}
	s.SoftwareDecode = decoder == "软件" && s.Width > 0
	rawDrops := get("frame-drop-count")
	s.drops = number(rawDrops)
	s.Details = fmt.Sprintf("视频  %s %d×%d · %.1f fps · 解码 %s · 丢帧 %.0f\n", s.Codec, s.Width, s.Height, s.FPS, decoder, s.drops) + s.Details
	if p.live != nil {
		dropped := p.live.Dropped()
		s.drops += float64(dropped)
		s.Details += fmt.Sprintf("\n实时流  队列丢帧 %d", dropped)
	}
	if p.relay != nil {
		s.Qualities = p.relay.Qualities()
		p.mediaReady = p.mediaReady || s.Width > 0 || s.Position > 0
		// Report the sender's position during buffering, without calling it ready.
		if !p.mediaReady && !s.Ended {
			s.Position = p.resume
		}
		s.StartFailed = s.Ended && !p.mediaReady
		if s.StartFailed && p.relay.retryOpening() && p.load(p.resume) == nil {
			s.Ended, s.StartFailed = false, false
		}
		if !s.Ended && !p.mediaReady {
			s.Buffering = true
			s.Playing = false
			s.Details = "媒体加载  正在读取播放清单"
			if len(s.Qualities) > 0 {
				s.Details = fmt.Sprintf("媒体加载  %d 档清晰度 · 等待首帧", len(s.Qualities))
			}
		}
		switch {
		case s.Buffering:
			s.mediaGrade = "较差"
		case rawDrops == "" || s.Width == 0:
			s.mediaGrade = "—"
		case s.drops > 10:
			s.mediaGrade = "一般"
		case s.drops > 2:
			s.mediaGrade = "良好"
		default:
			s.mediaGrade = "优秀"
		}
		s.QualityHeight = p.relay.selectedHeight()
		s.FixedTracks = p.relay.local
		s.SubtitleID = int(number(get("sid")))
		if s.SubtitleID > 0 {
			_ = p.syncSubtitlePosition()
		}
		n := min(128, int(number(get("track-list/count"))))
		for i := 0; i < n; i++ {
			k := fmt.Sprintf("track-list/%d/", i)
			if get(k+"type") != "sub" {
				continue
			}
			id := int(number(get(k + "id")))
			lang := get(k + "lang")
			if len(lang) > 32 || lang == "" {
				lang = fmt.Sprintf("字幕 %d", id)
			}
			s.Subtitles = append(s.Subtitles, Track{ID: id, Label: lang})
		}
		p.observeMedia(&s, decoder != "软件")
	}
	return s
}
