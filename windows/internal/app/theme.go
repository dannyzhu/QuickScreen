package app

import "github.com/egoist/mygo/ui"

// Palette holds QuickScreen's light and dark design tokens aligned with the macOS app.
type Palette struct {
	Dark bool

	Canvas  ui.Color
	Panel   ui.Color
	Raised  ui.Color
	Subtle   ui.Color
	Track    ui.Color
	TrackTab ui.Color
	Hover    ui.Color
	Pressed ui.Color
	Border  ui.Color
	Strong  ui.Color

	Text  ui.Color
	Text2 ui.Color
	Text3 ui.Color

	Brand      ui.Color
	BrandHover ui.Color
	BrandSoft  ui.Color
	BrandText  ui.Color
	BrandMuted ui.Color

	Success     ui.Color
	SuccessSoft ui.Color
	Warning     ui.Color
	WarningSoft ui.Color
	Danger      ui.Color
	DangerSoft  ui.Color
	Star        ui.Color

	Shadow ui.Color
	Scrim  ui.Color
}

var lightPal = Palette{
	Canvas:  ui.Hex("#F6F7FA"),
	Panel:   ui.Hex("#FFFFFF"),
	Raised:  ui.Hex("#FFFFFF"),
	Subtle:   ui.Hex("#F2F4F8"),
	Track:    ui.Hex("#DFE4EE"),
	TrackTab: ui.Hex("#F7F9FC"),
	Hover:    ui.Hex("#EBF0F7"),
	Pressed: ui.Hex("#DFE6F0"),
	Border:  ui.Hex("#E5E8EF"),
	Strong:  ui.Hex("#CFD6E1"),

	Text:  ui.Hex("#161A22"),
	Text2: ui.Hex("#5B6472"),
	Text3: ui.Hex("#8E97A6"),

	Brand:      ui.Hex("#0A7AFF"),
	BrandHover: ui.Hex("#0069E6"),
	BrandSoft:  ui.RGBA(10, 122, 255, 0.10),
	BrandText:  ui.Hex("#0968DA"),
	BrandMuted: ui.Hex("#7DB6FA"),

	Success:     ui.Hex("#16A34A"),
	SuccessSoft: ui.RGBA(22, 163, 74, 0.13),
	Warning:     ui.Hex("#D97706"),
	WarningSoft: ui.RGBA(217, 119, 6, 0.13),
	Danger:      ui.Hex("#DC2626"),
	DangerSoft:  ui.RGBA(220, 38, 38, 0.11),
	Star:        ui.Hex("#F5B400"),

	Shadow: ui.RGBA(16, 24, 40, 0.10),
	Scrim:  ui.RGBA(15, 20, 30, 0.36),
}

var darkPal = Palette{
	Dark:    true,
	Canvas:  ui.Hex("#11141A"),
	Panel:   ui.Hex("#181C24"),
	Raised:  ui.Hex("#1F242E"),
	Subtle:   ui.Hex("#232935"),
	Track:    ui.Hex("#131720"),
	TrackTab: ui.Hex("#202633"),
	Hover:    ui.Hex("#2A3140"),
	Pressed: ui.Hex("#323A4A"),
	Border:  ui.Hex("#2A303D"),
	Strong:  ui.Hex("#3B4456"),

	Text:  ui.Hex("#F1F4F8"),
	Text2: ui.Hex("#A5AEBC"),
	Text3: ui.Hex("#717A8A"),

	Brand:      ui.Hex("#2E9BFF"),
	BrandHover: ui.Hex("#4AA9FF"),
	BrandSoft:  ui.RGBA(46, 155, 255, 0.16),
	BrandText:  ui.Hex("#6CB8FF"),
	BrandMuted: ui.Hex("#325D8E"),

	Success:     ui.Hex("#2CC384"),
	SuccessSoft: ui.RGBA(44, 195, 132, 0.17),
	Warning:     ui.Hex("#F5A524"),
	WarningSoft: ui.RGBA(245, 165, 36, 0.17),
	Danger:      ui.Hex("#F87171"),
	DangerSoft:  ui.RGBA(248, 113, 113, 0.16),
	Star:        ui.Hex("#FACC15"),

	Shadow: ui.RGBA(0, 0, 0, 0.42),
	Scrim:  ui.RGBA(0, 0, 0, 0.56),
}

const (
	fsCaption = 11
	fsSmall   = 12
	fsBody    = 13
	fsTitle3  = 15
	fsTitle2  = 17
	fsTitle1  = 20
)

const (
	rControl = 8
	rCard    = 12
	rPanel   = 14
	rPill    = 999
)

func pal(c *ui.Context) *Palette {
	if c.Theme().Dark {
		return &darkPal
	}
	return &lightPal
}

func themeFor(base *ui.Theme, p *Palette) *ui.Theme {
	t := *base.WithAccent(p.Brand)
	t.Background = p.Panel
	t.Surface = p.Raised
	t.SurfaceHover = p.Hover
	t.SurfacePressed = p.Pressed
	t.Border = p.Strong
	t.Text = p.Text
	t.TextMuted = p.Text2
	t.Danger = p.Danger
	t.Warning = p.Warning
	t.Success = p.Success
	t.Radius = rControl
	t.FontSize = fsBody
	t.InactiveAccent = p.Brand
	return &t
}
