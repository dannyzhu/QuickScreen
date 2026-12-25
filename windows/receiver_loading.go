package main

import (
	"fmt"
	"strings"
	"time"

	"github.com/egoist/mygo/ui"
)

// Cache vector assets across frames. The gradient uses the same elliptical
// radii as the other receivers, independently of the window's aspect ratio.
var loadingBackground = ui.MustParseSVG([]byte(`<svg viewBox="0 0 100 100">
<defs><radialGradient id="g" cx=".5" cy=".43" r=".77" gradientTransform="translate(0 .43) scale(1 1.194805) translate(0 -.43)">
<stop offset="0" stop-color="#f3f4f6"/><stop offset=".55" stop-color="#e6e8ec"/><stop offset="1" stop-color="#d4d6db"/>
</radialGradient></defs><rect width="100" height="100" fill="url(#g)"/></svg>`))

var loadingMark = ui.MustParseSVG([]byte(`<svg viewBox="0 0 64 48">
<path d="M18 37H8Q3 37 3 32V8Q3 3 8 3H56Q61 3 61 8V32Q61 37 56 37H46" stroke="#717580" stroke-width="3.3" fill="none" stroke-linecap="round"/>
<path d="M31 28Q32 26.8 33 28L46 44Q47 45.65 45 45.65H19Q17 45.65 18 44Z" fill="#717580"/></svg>`))

var loadingSpinner = func() *ui.SVG {
	var svg strings.Builder
	svg.WriteString(`<svg viewBox="0 0 100 100">`)
	for i := 0; i < 8; i++ {
		fmt.Fprintf(&svg, `<rect x="45" width="10" height="27" rx="5" fill="#65666c" fill-opacity="%.3f" transform="rotate(%d 50 50)"/>`, .17+.115*float64(i), 45*i)
	}
	svg.WriteString("</svg>")
	return ui.MustParseSVG([]byte(svg.String()))
}()

func (p standbyCanvas) loading(c *ui.Context, percent int) {
	const message = "正在加载视频…"
	const tick = 110 * time.Millisecond
	w, h := p.w, p.h
	if w <= 0 || h <= 0 {
		return
	}
	em := max(960, w) * .0186 * float32(percent) / 100
	textWidth, _ := c.MeasureText(0, ui.Span{Text: message, Size: em, Weight: 500})
	textWidth = float32(int(textWidth) + 1)
	mark, gap := w*.06, w*.017
	width, height := textWidth+3.84*em, 2.48*em
	x, y := (w-width)/2, (h-mark*.75-gap-height)/2
	p.at(ui.Image(c, loadingBackground), 0, 0, w, h).Fit(ui.FillBox)
	p.at(ui.Image(c, loadingMark), (w-mark)/2, y, mark, mark*.75)
	y += mark*.75 + gap
	p.box(c, x, y, width, height, height/2, ui.Hex("#ffffff").Alpha(.72)).Shadow(0, 2, 5, 0, ui.Hex("#1b2330").Alpha(.08))
	phase := time.Duration(c.Now().UnixNano()) % (8 * tick)
	p.at(ui.Image(c, loadingSpinner), x+1.13*em, y+(height-em)/2, em, em).Rotate(45 * float32(phase/tick))
	p.text(c, message, x+2.71*em, y+(height-1.25*em)/2, textWidth, em, 500, 1, ui.Hex("#45454b"), true)
	c.After(tick - phase%tick)
}
