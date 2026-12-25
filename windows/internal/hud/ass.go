package hud

import (
	"fmt"
	"math"
	"strings"
)

// PlayButton is drawn in output pixels, so letterboxing and the source
// resolution never move the resume target away from the window center.
func PlayButton(w, h int) string {
	d := min(120, max(42, int(math.Round(float64(min(w, h))*0.14))))
	center := fmt.Sprintf(`{\an5\pos(%d,%d)\shad0\fscx%d\fscy%d\p1`, w/2, h/2, d, d)
	return center + `\bord1\3c&HFFFFFF&\3a&HB3&\1c&H000000&\1a&H61&}` + rounded(100, 100, 50) + "\n" +
		center + `\bord0\1c&HFFFFFF&\1a&H00&}m 0 0 n 39 29 l 73 50 39 71 39 29 n 100 100`
}

// A single libmpv overlay lives above the whole output (including letterbox
// bars), not in the source video's coordinate system. PlayResX=0 keeps pixels
// square when the output changes aspect ratio.
func (p Panel) ASS(w, h float32) (string, int) {
	if w <= 0 || h <= 0 {
		w, h = 960, 540
	}
	resY := int(math.Round(float64(h / p.Scale(w, h))))
	var b strings.Builder
	fmt.Fprintf(&b, `{\an7\pos(%d,%d)\shad0\bord1\3c&HFFFFFF&\3a&HCC&\1c&H000000&\1a&H40&\p1}%s`+"\n", Margin, Margin, rounded(Width, int(p.Height), Radius))
	if p.Divider != 0 {
		fmt.Fprintf(&b, `{\an7\pos(%d,%.0f)\shad0\bord0\1c&HFFFFFF&\1a&HD6&\p1}m 0 0 l 520 0 520 1 0 1`+"\n", Margin+Inset, Margin+p.Divider)
	}
	fmt.Fprintf(&b, `{\an7\pos(%d,%d)\shad0\bord0\1c&H%s&\1a&H00&\p1}%s`+"\n", Margin+Inset, Margin+14, bgr(p.Badge), rounded(Dot, Dot, Dot/2))
	for _, r := range p.Runs {
		// libass sizes include the font's descent and leading. Keep the
		// glyphs centered within the same 14pt line box as the native view.
		fmt.Fprintf(&b, `{\an7\pos(%.1f,%.1f)\q2\shad0\bord0\fn%s\b%d\fs%.2f\1c&H%s&\1a&H00&}%s`+"\n",
			Margin+r.X, Margin+r.Y, Font, r.Weight, r.Size*1.2, bgr(r.Color), plainText.Replace(r.Text))
	}
	return strings.TrimSuffix(b.String(), "\n"), resY
}

// Treat all diagnostic text as data, including braces, line escapes and
// slashes from system strings. Only the renderer may supply ASS commands.
var plainText = strings.NewReplacer("\\", "＼", "{", "｛", "}", "｝", "\r", " ", "\n", " ")

func bgr(hex string) string { return strings.ToUpper(hex[5:7] + hex[3:5] + hex[1:3]) }

func rounded(w, h, r int) string {
	k := int(math.Round(float64(r) * 0.447715))
	return fmt.Sprintf("m %d 0 l %d 0 b %d 0 %d %d %d %d l %d %d b %d %d %d %d %d %d l %d %d b %d %d 0 %d 0 %d l 0 %d b 0 %d %d 0 %d 0",
		r, w-r, w-k, w, k, w, r, w, h-r, w, h-k, w-k, h, w-r, h, r, h, k, h, h-k, h-r, r, k, k, r)
}
