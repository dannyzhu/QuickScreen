package main

import (
	"bytes"
	"image"
	"math"
	"slices"
	"time"

	"github.com/egoist/mygo/ui"
	"quickscreen/internal/receiver"
)

// Keep at most the visible and next poster in memory. Decoding never touches
// the window: the UI goroutine takes ownership via a one-shot buffered channel.
type standbyAsset struct {
	id       string
	limit    int
	adaptive bool
	ready    chan standbyDecoded
	standbyDecoded
}
type standbyDecoded struct {
	bitmap *ui.Bitmap
	light  bool
}

func (a *standbyAsset) load(id string, limit int, adaptive bool, fetch func(string) []byte, refresh func()) {
	if id == "" || fetch == nil {
		*a = standbyAsset{}
		return
	}
	if a.id != id || a.limit != limit || a.adaptive != adaptive {
		ready := make(chan standbyDecoded, 1)
		*a = standbyAsset{id: id, limit: limit, adaptive: adaptive, ready: ready}
		go func() {
			raw := fetch(id)
			bitmap, _ := ui.DecodeBitmapScaled(raw, limit)
			ready <- standbyDecoded{bitmap: bitmap, light: adaptive && bitmap != nil && standbyBright(raw)}
			if refresh != nil {
				refresh()
			}
		}()
	}
	select {
	case d := <-a.ready:
		a.standbyDecoded = d
		a.ready = nil
	default:
	}
}

// The adaptive card follows the wallpaper behind it. Sample only a coarse
// grid on the right; never read the user's screen or the playback surface.
func standbyBright(raw []byte) bool {
	img, _, err := image.Decode(bytes.NewReader(raw))
	if err != nil {
		return false
	}
	b := img.Bounds()
	sum, n := uint64(0), uint64(0)
	for y := b.Min.Y; y < b.Max.Y; y += max(1, b.Dy()/12) {
		for x := b.Min.X + b.Dx()*2/3; x < b.Max.X; x += max(1, b.Dx()/18) {
			r, g, b, _ := img.At(x, y).RGBA()
			sum += uint64(3*r + 6*g + b)
			n++
		}
	}
	return sum > n*10*37000
}

type standbySlides struct {
	current, next, logo standbyAsset
	since, fade         time.Time
}

func (v *standbyView) wallpaper(c *ui.Context, p standbyCanvas, s receiver.State, fetch func(string) []byte, now time.Time, left float32) (light, broken bool) {
	ids := s.Wallpapers
	if len(ids) == 0 {
		ids = []string{"alpine.jpg", "coast.jpg", "dunes.jpg"}
	}
	if s.Template == "meeting" || fetch == nil {
		v.current = standbyAsset{}
		v.next = standbyAsset{}
		v.since = time.Time{}
		v.fade = time.Time{}
		return false, false
	}
	limit := 1920
	if s.Wallpaper4K {
		limit = 3840
	}
	i := slices.Index(ids, v.current.id)
	if i < 0 || limit != v.current.limit {
		i = 0
		v.since = time.Time{}
		v.fade = time.Time{}
	}
	v.current.load(ids[i], limit, s.CardTheme == "auto", fetch, v.invalidate)
	if v.current.ready != nil {
		return false, false
	}
	if v.since.IsZero() {
		v.since = now
	}
	interval := time.Duration(s.WallpaperInterval) * time.Second
	var mix float32
	if interval > 0 && len(ids) > 1 {
		nextID := ids[(i+1)%len(ids)]
		if v.next.id != nextID {
			v.fade = time.Time{}
		}
		v.next.load(nextID, limit, s.CardTheme == "auto", fetch, v.invalidate)
		wait := interval - now.Sub(v.since)
		switch {
		case wait > 0:
			c.After(wait)
		case v.next.ready == nil:
			if v.fade.IsZero() {
				v.fade = now
			}
			mix = float32(now.Sub(v.fade).Seconds() / 1.2)
			if mix >= 1 {
				v.current = v.next
				v.next = standbyAsset{}
				v.since = v.fade
				v.fade = time.Time{}
				mix = 0
				c.After(interval - now.Sub(v.since))
			} else {
				mix = mix * mix * (3 - 2*mix)
				c.After(time.Second / 30)
			}
		}
	} else {
		v.next = standbyAsset{}
		v.fade = time.Time{}
	}
	x, y, w, h, r := float32(0), float32(0), p.w, p.h, float32(0)
	if s.Template == "classic" {
		x, y, w, h, r = 36, 36, left-36, p.h-72, 24
	}
	p.box(c, x, y, w, h, r, ui.Hex("#090e1a")).Clip().Children(func() {
		draw := func(src standbyAsset, since time.Time, opacity float32) {
			if src.bitmap == nil || opacity <= 0 {
				return
			}
			fit := ui.Cover
			if s.FitMode == "contain" {
				fit = ui.Contain
			}
			zoom, u, v := standbyTransform(s.WallpaperMotion, now.Sub(since))
			e := p.at(ui.Image(c, src.bitmap), w*(1-zoom)*u, h*(1-zoom)*v, w*zoom, h*zoom)
			e.Fit(fit).ObjectPosition(u, v).Opacity(opacity)
		}
		draw(v.current, v.since, 1)
		draw(v.next, v.fade, mix)
	})
	if s.Template == "minimal" {
		p.at(ui.Box(c), 0, 0, w, h).Gradient(ui.RGBA(9, 14, 26, 0), ui.RGBA(9, 14, 26, float32(s.PanelBgOpacityPct)*.0045), 90)
	}
	if s.WallpaperMotion != "none" && v.current.bitmap != nil {
		c.After(time.Second / 30)
	}
	return v.current.light, v.current.bitmap == nil
}

// Each layer keeps its own timeline across fades. Never rewind the outgoing
// layer at an interval boundary or when the incoming image is still decoding.
func standbyTransform(mode string, age time.Duration) (zoom, x, y float32) {
	zoom, x, y = 1, .5, .5
	t := age.Seconds()
	if mode == "pan" || mode == "both" {
		zoom += .035
		x += .42 * float32(math.Sin(t*.105))
		y += .32 * float32(math.Sin(t*.085))
	}
	if mode == "breathe" || mode == "both" {
		zoom += .025 * float32(1-math.Cos(t*.24))
	}
	return
}
