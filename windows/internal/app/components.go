package app

import "github.com/egoist/mygo/ui"

type btnStyle int

const (
	btnSecondary btnStyle = iota
	btnPrimary
	btnOutlineBrand
	btnGhost
	btnDanger
	btnDangerSolid
)

func actionButton(c *ui.Context, style btnStyle, ic *ui.SVG, label string) ui.Element {
	p := pal(c)
	b := ui.ButtonBase(c).Gap(6).AlignItems(ui.Center).Justify(ui.Center).Radius(rControl).Height(30).PaddingX(12).Label(label)
	fg, bg := p.Text, p.Raised
	switch style {
	case btnPrimary:
		fg, bg = ui.Hex("#FFFFFF"), p.Brand
		if b.Hovered() {
			bg = p.BrandHover
		}
		if b.Pressed() {
			bg = p.BrandHover.Mix(ui.Hex("#000000"), 0.08)
		}
	case btnOutlineBrand:
		fg, bg = p.BrandText, p.BrandSoft
		b.Border(1.5, p.Brand.Alpha(0.55))
		if b.Hovered() {
			bg = p.Brand.Alpha(0.16)
		}
		if b.Pressed() {
			bg = p.Brand.Alpha(0.22)
		}
	case btnSecondary:
		b.Border(1, p.Strong)
		if b.Hovered() {
			bg = p.Hover
		}
		if b.Pressed() {
			bg = p.Pressed
		}
	case btnGhost:
		bg = ui.Transparent
		fg = p.Text2
		if b.Hovered() {
			bg, fg = p.Hover, p.Text
		}
		if b.Pressed() {
			bg = p.Pressed
		}
	case btnDanger:
		fg, bg = p.Danger, p.DangerSoft
		if b.Hovered() {
			bg = p.Danger.Alpha(0.18)
		}
	case btnDangerSolid:
		fg, bg = ui.Hex("#FFFFFF"), p.Danger
		if b.Hovered() {
			bg = p.Danger.Mix(ui.Hex("#000000"), 0.08)
		}
	}
	b.Background(bg).TextColor(fg)
	b.Children(func() {
		if ic != nil {
			ui.Icon(c, ic).FontSize(14)
		}
		if label != "" {
			ui.Text(c, label).FontSize(fsSmall).FontWeight(600).SingleLine()
		}
	})
	return b
}

// primaryActionPill renders the large centered full-row cast CTA button above the footer.
func primaryActionPill(c *ui.Context, ic *ui.SVG, label string, danger bool, disabled bool) ui.Element {
	p := pal(c)
	b := ui.ButtonBase(c).
		Height(44).
		Radius(rPill).
		PaddingX(24).
		Gap(8).
		AlignItems(ui.Center).
		Justify(ui.Center).
		Label(label)
	if disabled {
		b.Disabled(true)
	}

	fg := ui.Hex("#FFFFFF")
	bg := p.Brand
	switch {
	case disabled:
		bg = p.BrandMuted
	case danger:
		bg = p.Danger
		if b.Hovered() {
			bg = p.Danger.Mix(ui.Hex("#000000"), 0.08)
		}
		if b.Pressed() {
			bg = p.Danger.Mix(ui.Hex("#000000"), 0.14)
		}
	default:
		if b.Hovered() {
			bg = p.BrandHover
		}
		if b.Pressed() {
			bg = p.BrandHover.Mix(ui.Hex("#000000"), 0.08)
		}
	}

	if !disabled {
		b.Shadow(0, 2, 8, 0, bg.Alpha(0.28))
	}
	b.Background(bg).TextColor(fg).Children(func() {
		if ic != nil {
			ui.Icon(c, ic).FontSize(17)
		}
		ui.Text(c, label).FontSize(15).FontWeight(650).SingleLine()
	})
	return b
}

// pillBadge draws a small rounded tag (e.g. green 4K badge or monospace Quick Code badge).
func pillBadge(c *ui.Context, text string, bg, fg ui.Color, mono bool) {
	ui.Box(c).Background(bg).Radius(5).PaddingX(7).PaddingY(2).Children(func() {
		t := ui.Text(c, text).FontSize(fsCaption).FontWeight(600).TextColor(fg).SingleLine()
		if mono {
			t.Font("monospace")
		}
	})
}

// segOption describes one segment in a styled segmented bar.
type segOption struct {
	ID    string
	Label string
}

// segmentedBar renders a distinctly recessed segmented pill track with visible
// tab candidate capsules so every selectable option unmistakably reads as a tab.
func segmentedBar(c *ui.Context, keyPrefix string, options []segOption, activeID string, onSelect func(id string)) {
	p := pal(c)
	ui.Row(c).
		Background(p.Track).
		Border(1, p.Strong).
		Radius(rControl + 2).
		Padding(3).
		Gap(4).
		AlignItems(ui.Stretch).
		Children(func() {
			for _, opt := range options {
				selected := opt.ID == activeID
				id := opt.ID
				c.Key(keyPrefix + ":" + id)
				b := ui.ButtonBase(c).
					Grow(1).
					Height(30).
					Radius(rControl).
					PaddingX(10).
					AlignItems(ui.Center).
					Justify(ui.Center).
					Cursor(ui.CursorPointer).
					Label(opt.Label)
				bg := p.TrackTab
				fg := p.Text2
				if selected {
					bg = p.Brand
					fg = ui.Hex("#FFFFFF")
					b.Shadow(0, 1, 3, 0, p.Brand.Alpha(0.32))
				} else {
					b.Border(1, p.Strong.Alpha(0.5))
					if b.Hovered() {
						bg = p.Raised
						fg = p.Text
						b.Border(1, p.Brand.Alpha(0.45))
					} else if b.Pressed() {
						bg = p.Pressed
						fg = p.Text
					}
				}
				b.Background(bg).TextColor(fg).Children(func() {
					ui.Text(c, opt.Label).FontSize(fsSmall).FontWeight(600).SingleLine()
				})
				if b.Clicked() && !selected {
					onSelect(id)
				}
			}
		})
}

// sectionCard draws a subtle rounded container card matching the macOS right-column panels.
func sectionCard(c *ui.Context, fn func()) {
	p := pal(c)
	ui.Column(c).
		Background(p.Subtle).
		Border(1, p.Border).
		Radius(rCard).
		Padding(10, 12, 10, 12).
		Gap(8).
		Children(fn)
}
