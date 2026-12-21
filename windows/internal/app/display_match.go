package app

import (
	"fmt"
	"github.com/egoist/mygo/ui"
)

type ReceiverScreen struct {
	ID            string
	Width, Height uint32
}

type MatchedMode struct {
	Tier, Width, Height uint32
}

type DisplayMatch struct {
	CurrentID                  string
	Choices                    []ReceiverScreen
	Options                    struct{ Tier, Scale uint32 }
	ResolvedScale, ActualScale uint32
	Modes                      []MatchedMode
	Actual                     *MatchedMode
}

func (m MatchedMode) label() string {
	titles := map[uint32]string{0: "自动匹配", 1080: "低延迟", 1440: "均衡"}
	return fmt.Sprintf("%s · %d×%d", titles[m.Tier], m.Width, m.Height)
}

func (d *DisplayMatch) selectedMode() MatchedMode {
	for _, m := range d.Modes {
		if m.Tier == d.Options.Tier {
			return m
		}
	}
	if len(d.Modes) > 0 {
		return d.Modes[0]
	}
	return MatchedMode{}
}

func (s ReceiverScreen) label(i int) string {
	return fmt.Sprintf("显示器 %d · %d×%d", i+1, s.Width, s.Height)
}

func (d *DisplayMatch) scaleLabel(v uint32) string {
	if v == 0 {
		return fmt.Sprintf("自动 · %d%%", d.ResolvedScale)
	}
	return fmt.Sprintf("%d%%", v)
}

func (a *App) syncDisplayControls() {
	a.receiverScreenChoice = ""
	a.desktopScaleChoice = ""
	if d := a.Snap.DisplayMatch; d != nil {
		if len(d.Modes) > 0 {
			a.extendPresetChoice = d.selectedMode().label()
		}
		for i, s := range d.Choices {
			if s.ID == d.CurrentID {
				a.receiverScreenChoice = s.label(i)
			}
		}
		a.desktopScaleChoice = d.scaleLabel(d.Options.Scale)
	}
}

func (a *App) receiverScreenControl(c *ui.Context, p *Palette) {
	d := a.Snap.DisplayMatch
	if d == nil || len(d.Choices) == 0 || a.Snap.SessionState.Kind != "streaming" {
		return
	}
	labels := make([]string, len(d.Choices))
	for i, s := range d.Choices {
		labels[i] = s.label(i)
	}
	ui.Text(c, "接收端显示器").FontSize(fsCaption).FontWeight(600).TextColor(p.Text2)
	c.Key("sel-receiver-screen")
	if ui.Select(c, &a.receiverScreenChoice, labels).FillWidth().Changed() && a.Be != nil {
		for i, label := range labels {
			if label == a.receiverScreenChoice && d.Choices[i].ID != d.CurrentID {
				a.Be.UpdateExtendPreset("receiver:" + d.Choices[i].ID)
				break
			}
		}
	}
}

func (a *App) matchedDisplayControls(c *ui.Context, p *Palette) {
	d := a.Snap.DisplayMatch
	if len(d.Modes) == 0 {
		ui.Text(c, "接收端显示器已断开").TextColor(p.Warning)
		return
	}
	vm := a.Snap.VddStatus.Kind == "vmware_tools"
	labels := make([]string, len(d.Modes))
	for i, m := range d.Modes {
		labels[i] = m.label()
	}
	c.Key("sel-extend-preset")
	if ui.Select(c, &a.extendPresetChoice, labels).FillWidth().Changed() && a.Be != nil {
		for i, label := range labels {
			if label == a.extendPresetChoice {
				a.Be.UpdateExtendPreset(fmt.Sprintf("display:%d:%d", d.Modes[i].Tier, d.Options.Scale))
				break
			}
		}
	}
	if vm {
		ui.Text(c, "缩放比例由 Windows 控制").FontSize(fsCaption).TextColor(p.Text2)
		return
	}
	ui.Row(c).Gap(10).AlignItems(ui.Center).Children(func() {
		ui.Text(c, "桌面缩放").FontSize(fsSmall).TextColor(p.Text).Shrink(0)
		values := []uint32{0, 100, 150, 200}
		labels := make([]string, len(values))
		for i, v := range values {
			labels[i] = d.scaleLabel(v)
		}
		c.Key("sel-desktop-scale")
		if ui.Select(c, &a.desktopScaleChoice, labels).FillWidth().Changed() && a.Be != nil {
			for i, label := range labels {
				if label == a.desktopScaleChoice {
					a.Be.UpdateExtendPreset(fmt.Sprintf("display:%d:%d", d.Options.Tier, values[i]))
					break
				}
			}
		}
	})
	m := d.selectedMode()
	if v := d.Actual; v != nil && (m.Width != v.Width || m.Height != v.Height || d.ResolvedScale != d.ActualScale) {
		ui.Text(c, fmt.Sprintf("驱动实际模式 %d×%d · %d%%，画面保持原比例", v.Width, v.Height, d.ActualScale)).FontSize(fsCaption).TextColor(p.Warning)
	}
}
