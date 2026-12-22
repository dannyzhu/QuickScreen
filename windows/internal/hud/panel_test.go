package hud_test

import (
	"strings"
	"testing"
	"unicode/utf8"

	"quickscreen/internal/hud"
)

func TestPanelFitsAndWrapsWithoutLosingEndpoints(t *testing.T) {
	a := "[2001:db8:1111:2222:3333:4444:5555:6666]:50001"
	b := "[2001:db8:1111:2222:3333:4444:5555:7777]:50002"
	text := "QuickScreen 性能与链路调试\n目标屏幕  5120×2880@60Hz · 全屏\n投屏状态  Direct · 播放中\n视频  H.265\n视频通道  UDP | " + a + " → " + b + "\n音频接收  " + strings.Repeat("网络缓冲", 30)
	p := hud.Layout(text)
	var values []string
	for _, r := range p.Runs {
		if r.Weight == 500 {
			if len(values) > 0 && r.X != p.Runs[2].X {
				t.Errorf("value column shifted for %q", r.Text)
			}
			values = append(values, r.Text)
		}
		if r.Y+14 > p.Height || !utf8.ValidString(r.Text) {
			t.Fatal(r)
		}
	}
	all := strings.Join(values, " ")
	if !strings.Contains(all, a) || !strings.Contains(all, b) || strings.Count(strings.ReplaceAll(all, " ", ""), "网络缓冲") != 30 {
		t.Fatal(all)
	}
	for _, size := range [][2]float32{{240, 135}, {400, 225}, {960, 540}, {3840, 2160}, {600, 1200}, {3440, 1440}} {
		s := p.Scale(size[0], size[1])
		if s <= 0 || (hud.Width+2*hud.Margin)*s > size[0] || (p.Height+2*hud.Margin)*s > size[1] {
			t.Fatal(size, s)
		}
	}
}
