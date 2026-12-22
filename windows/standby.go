package main

import (
	"fmt"
	"math"
	"strings"
	"time"

	"github.com/egoist/mygo/ui"
	"quickscreen/internal/hud"
	"quickscreen/internal/receiver"
)

// Use the same 960 x 540 logical canvas as the TV and Mac receivers.
type standbyCanvas struct {
	w, h, scale, dx, dy float32
}

func (p standbyCanvas) at(e ui.Element, x, y, w, h float32) ui.Element {
	return e.Absolute().Left((x+p.dx)*p.scale).Top((y+p.dy)*p.scale).Size(w*p.scale, h*p.scale)
}
func (p standbyCanvas) box(c *ui.Context, x, y, w, h, r float32, col ui.Color) ui.Element {
	return p.at(ui.Box(c), x, y, w, h).Radius(r * p.scale).Background(col)
}
func (p standbyCanvas) text(c *ui.Context, s string, x, y, w, size float32, weight, lines int, col ui.Color, center bool) {
	if s == "" || w <= 0 {
		return
	}
	e := p.at(ui.Text(c, s), x, y, w, size*1.35*float32(lines)).TextColor(col).FontWeight(weight).FontSize(size * p.scale).LineHeight(1.25).MaxLines(lines)
	if center {
		e.TextAlign(ui.Center)
	}
}

type standbyView struct {
	standbySlides
	invalidate func()
	qrURL      string
	qr         *ui.Bitmap
}

func (v *standbyView) render(c *ui.Context, s receiver.State, image func(string) []byte, hud string) {
	w, h := c.Size()
	if w <= 0 || h <= 0 {
		return
	}
	scale := min(w/960, h/540)
	p := standbyCanvas{w: w / scale, h: h / scale, scale: scale}
	now := c.Now()
	ui.Box(c).Size(w, h).Gradient(ui.Hex("#090e1a"), ui.Hex("#17294a"), 115).Clip().Children(func() {
		left := p.w * (1 - float32(s.PanelWidthPct)/100)
		bright, broken := v.wallpaper(c, p, s, image, now, left)
		logoID := ""
		if s.LogoVisible {
			logoID = s.LogoID
		}
		v.logo.load(logoID, 1024, false, image, v.invalidate)
		if s.OledPixelShift {
			phase := float64(now.Unix()/60) * math.Pi / 180
			p.dx = 3 * float32(math.Cos(3*phase))
			p.dy = 3 * float32(math.Sin(2*phase))
		}
		name := strings.TrimSpace(s.CustomBroadcastName)
		if name == "" {
			name = s.Name
		}
		light := s.CardTheme == "light" || s.CardTheme == "auto" && bright
		p.brand(c, s, name, now, left, light, v.logo.bitmap)
		clear := v.code(c, p, s)
		if (s.Template == "meeting" || broken) && s.StandbyGuide {
			p.guide(c, s, name, left, clear)
		}
		if s.Debug && hud != "" {
			p.debug(c, hud)
		}
	})
	c.After(time.Minute - time.Duration(now.Second())*time.Second)
}

func (p standbyCanvas) brand(c *ui.Context, s receiver.State, name string, now time.Time, left float32, light bool, logo *ui.Bitmap) {
	x := min(p.w-164, left+float32(s.PanelMarginLeftDp))
	y := float32(s.PanelMarginTopDp)
	w := max(150, p.w-x-float32(s.PanelMarginRightDp))
	h := p.h - y - float32(s.PanelMarginBottomDp)
	bg, main, sub, accent := ui.Hex("#0f172a"), ui.Hex("#f8fafc"), ui.Hex("#cbd5e1"), ui.Hex("#93c5fd")
	if light {
		bg, main, sub, accent = ui.Hex("#f8fafc"), ui.Hex("#0f172a"), ui.Hex("#334155"), ui.Hex("#1d4ed8")
	}
	p.box(c, x, y, w, h, 24, bg.Alpha(float32(s.PanelBgOpacityPct)/100))
	pad := min(24, w*.08)
	line := w - pad*2
	x += pad
	bottom := y + h - 18
	top := y + 18
	center := s.InfoAlign == "center"
	// Reserve footer and connection details when margins and fonts are large.
	estimate := float32(125 + s.RoomFontSizeSp)
	if logo != nil {
		estimate += float32(s.LogoHeightDp) + 10
	}
	if s.CompanyName != "" {
		estimate += float32(s.TitleFontSizeSp)*1.3 + 12
	}
	if s.StandbyClock {
		estimate += float32(s.TimeFontSizeSp) * 1.3
	}
	if s.StandbyDate {
		estimate += float32(s.DateFontSizeSp) * 1.3
	}
	if s.TemporaryPIN != "" {
		estimate += 30
	}
	if s.ShowWifiHint && s.WifiSsid != "" {
		estimate += 18
	}
	k := min(1, (h-78)/estimate)
	label := func(text string, size float32, weight int, color ui.Color, gap float32) {
		if text == "" {
			return
		}
		size *= k
		p.text(c, text, x, top, line, size, weight, 1, color, center)
		top += size*1.3 + gap*k
	}
	if logo != nil {
		height := float32(s.LogoHeightDp) * k
		e := p.at(ui.Image(c, logo), x, top, line, height).Fit(ui.Contain)
		if !center {
			e.ObjectPosition(0, .5)
		}
		top += height + 10*k
	}
	label(s.CompanyName, float32(s.TitleFontSizeSp), 700, main, 13)
	if s.StandbyClock {
		stamp := "15:04"
		if !s.Clock24h {
			stamp = "03:04 PM"
		}
		label(now.Format(stamp), min(float32(s.TimeFontSizeSp), line/float32(len(stamp))/.57), 600, main, 3)
	}
	if s.StandbyDate {
		label(now.Format("2006年01月02日")+" · 星期"+string([]rune("日一二三四五六")[now.Weekday()]), min(float32(s.DateFontSizeSp), line/12), 400, sub, 16)
	}
	label(name, float32(s.RoomFontSizeSp), 600, main, 10)
	if s.ShowWifiHint && s.WifiSsid != "" {
		label("Wi-Fi  "+s.WifiSsid, 13, 500, sub, 3)
	}
	if s.ShowQuickCode {
		code := "电脑快连码  " + s.Code
		if s.Code == "" {
			code = "电脑直连地址"
		}
		if s.Host == "" {
			code = "请检查局域网连接"
		}
		label(code, min(15, line/10), 700, accent, 2)
		if s.Host != "" {
			label(fmt.Sprintf("IP 地址  %s:%d", s.Host, s.ControlPort), min(13, line/15), 500, sub, 4)
		}
	}
	if s.TemporaryPIN != "" {
		label("防误投 PIN  "+s.TemporaryPIN, 15, 700, accent, 4)
	}
	if bottom-top > 58 {
		p.text(c, s.WelcomeNotice, x, top+4, line, 13, 400, min(2, int((bottom-top-40)/18)), sub, center)
	}
	network := "网络未连接"
	if s.Host != "" {
		network = "局域网已连接"
	}
	if d := s.Current; d != nil {
		network = fmt.Sprintf("%d×%d@%dHz · %s", d.Width, d.Height, d.Hz, network)
	}
	engine := "QuickScreen"
	if s.Version != "" {
		engine += " v" + strings.TrimPrefix(s.Version, "v")
	}
	if s.AirReady {
		engine += " · AirPlay"
	}
	if s.DirectReady {
		engine += fmt.Sprintf(" · Direct:%d", s.ControlPort)
	}
	p.text(c, network, x, bottom-35, line, min(12, line/17), 500, 1, sub.Alpha(.88), center)
	p.text(c, engine, x, bottom-16, line, min(12, line/21), 400, 1, sub.Alpha(.76), center)
}

func (p standbyCanvas) guide(c *ui.Context, s receiver.State, name string, left, clear float32) {
	h := p.h - 72 - clear
	w := left - 52
	p.box(c, 36, 36, w, h, 24, ui.Hex("#101c32").Alpha(.9))
	p.text(c, "投屏到「"+name+"」", 62, 57, w-52, 26, 700, 1, ui.Hex("#f8fafc"), false)
	rows := [][2]string{{"iPhone / iPad", "在控制中心打开「屏幕镜像」"}, {"Windows / macOS", "在 QuickScreen 选择镜像、扩展副屏或应用窗口"}, {"DLNA", "在播放器中选择此屏幕"}}
	if !s.AirReady {
		rows[0][1] = "AirPlay 暂未就绪"
	}
	if !s.DLNAReady {
		rows[2][1] = "DLNA 暂未就绪"
	}
	if s.ShowQuickCode && s.Code != "" {
		rows[2] = [2]string{"手动连接", "输入电脑快连码  " + s.Code}
	}
	step := min(100, (h-90)/3)
	for i, row := range rows {
		y := float32(107) + float32(i)*step
		p.box(c, 60, y, w-48, step-9, 12, ui.RGBA(255, 255, 255, .09))
		p.text(c, row[0], 76, y+step*.12, w-80, min(13, .23*step), 600, 1, ui.Hex("#93c5fd"), false)
		p.text(c, row[1], 76, y+step*.42, w-80, min(17, .27*step), 600, 1, ui.Hex("#f8fafc"), false)
	}
}

func (v *standbyView) code(c *ui.Context, p standbyCanvas, s receiver.State) float32 {
	url := s.GuideURL
	if s.HideStandbyQr || s.Host == "" || url != fmt.Sprintf("http://%s:%d/guide", s.Host, s.WebPort) {
		url = ""
	}
	remote := s.RemoteQR != ""
	if remote {
		url = s.RemoteQR
	}
	if url != v.qrURL {
		v.qrURL = url
		v.qr = nil
		if url != "" {
			v.qr, _ = ui.DecodeBitmap(receiver.QR(url))
		}
	}
	if v.qr == nil {
		return 0
	}
	size := float32(s.QRSizeDp)
	title := "手机扫码查看投屏指引"
	if remote {
		title = "扫码打开手机遥控"
		size = max(100, size)
		url = ""
	}
	pad := max(6, size*.1)
	w := size + pad*2
	if s.QRShowText {
		w += 164
	}
	y := p.h - 32 - size - pad*2
	p.box(c, 36, y, w, size+pad*2, 10, ui.Hex("#ffffff"))
	p.at(ui.Image(c, v.qr), 36+pad, y+pad, size, size)
	if !s.ShowQuickCode {
		url = ""
	}
	if s.QRShowText {
		x := 48 + size + 2*pad
		rowY := y + pad + size/2 - 14
		if url == "" {
			rowY += 7
		}
		p.text(c, title, x, rowY, 145, 12, 700, 1, ui.Hex("#0f172a"), false)
		p.text(c, url, x, y+pad+size/2+2, 145, 9, 400, 1, ui.Hex("#475569"), false)
	}
	return size + pad*2 + 10
}

func (p standbyCanvas) debug(c *ui.Context, text string) {
	panel := hud.Layout(text)
	scale := panel.Scale(p.w*p.scale, p.h*p.scale)
	if scale <= 0 || panel.Height == 0 {
		return
	}
	// Debug information stays anchored even when the wallpaper shifts.
	p = standbyCanvas{scale: scale, dx: hud.Margin, dy: hud.Margin}
	p.box(c, 0, 0, hud.Width, panel.Height, hud.Radius, ui.RGBA(0, 0, 0, .75)).Border(scale, ui.RGBA(255, 255, 255, .20))
	if panel.Divider > 0 {
		p.box(c, hud.Inset, panel.Divider, hud.Width-2*hud.Inset, 1, 0, ui.RGBA(255, 255, 255, .16))
	}
	p.box(c, hud.Inset, 14, hud.Dot, hud.Dot, hud.Dot/2.0, ui.Hex(panel.Badge))
	for _, run := range panel.Runs {
		p.at(ui.Text(c, run.Text), run.X, run.Y, hud.Width-hud.Inset-run.X, 16).
			Font(hud.Font).FontSize(run.Size * scale).FontWeight(run.Weight).TextColor(ui.Hex(run.Color)).LineHeight(1.25).MaxLines(1)
	}
}
