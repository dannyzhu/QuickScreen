// Package hud lays out the receiver overlay once for both native standby
// and video. Dimensions and colors follow macOS ReceiverHUD.swift.
package hud

import (
	"strings"
	"unicode"
)

const (
	Width     = 544
	Margin    = 16
	Radius    = 10
	Inset     = 12
	Dot       = 7
	Label     = "#94a3b8"
	Highlight = "#87f0ab"
	Font      = "Consolas"
)

type Run struct {
	Text, Color string
	X, Y, Size  float32
	Weight      int
}

type Panel struct {
	Runs            []Run
	Badge           string
	Height, Divider float32
}

func (p Panel) Scale(w, h float32) float32 {
	fit := min(max(float32(.75), min(w/960, h/540)), w/(Width+2*Margin), h/(p.Height+2*Margin))
	return max(0, fit*.70)
}

// Budget for a 10.5pt monospaced face and full-width CJK fallback. Keep
// endpoints and units intact where possible, breaking oversized tokens only
// at a rune boundary. Continuations start at the value, never the label.
func advance(r rune) float32 {
	if r < 128 {
		return 6.4
	}
	return 11
}
func split(text string, width float32) (string, string) {
	var used float32
	last := 0
	for i, r := range text {
		if unicode.IsSpace(r) {
			last = i
		}
		used += advance(r)
		if used > width && i > 0 {
			if last > 0 {
				i = last
			}
			return strings.TrimSpace(text[:i]), strings.TrimSpace(text[i:])
		}
	}
	return text, ""
}

func Layout(text string) Panel {
	p := Panel{Badge: Label}
	y := float32(10)
	for i, line := range strings.Split(strings.TrimSpace(text), "\n") {
		if strings.TrimSpace(line) == "" {
			continue
		}
		if i == 0 {
			p.Runs = append(p.Runs, Run{line, "#ffffff", 25, y, 11.5, 700})
			y += 17
			continue
		}
		key, value, ok := strings.Cut(line, "  ")
		if !ok {
			key, value = "", line
		}
		color := "#ffffff"
		switch key {
		case "投屏状态":
			p.Divider = y + 2
			y += 8
			color = Highlight
		case "质量延迟":
			switch {
			case strings.Contains(value, "优秀"):
				p.Badge = "#4ade80"
			case strings.Contains(value, "良好"):
				p.Badge = Highlight
			case strings.Contains(value, "一般"):
				p.Badge = "#fcd34d"
			case strings.Contains(value, "较差"):
				p.Badge = "#f87171"
			}
		}
		x := float32(Inset)
		if key != "" {
			p.Runs = append(p.Runs, Run{key + ":", Label, x, y, 10.5, 600})
			for _, r := range key {
				x += advance(r)
			}
			x = max(x+13, Inset+60)
		}
		for {
			var part string
			part, value = split(value, Width-Inset-x)
			p.Runs = append(p.Runs, Run{part, color, x, y, 10.5, 500})
			y += 14
			if value == "" {
				break
			}
		}
		y += 3
	}
	if len(p.Runs) > 0 {
		p.Height = y + 7
	}
	return p
}
