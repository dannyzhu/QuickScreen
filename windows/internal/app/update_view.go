package app

import (
	"github.com/egoist/mygo/ui"
	"quickscreen/internal/update"
)

type Updates struct {
	Preferences              update.Preferences
	Version, Status, Path    string
	Available                *update.Package
	Working, Visible, Manual bool
	Action                   func(string)
}

func (a *App) UpdateBusy() bool {
	return a.Receive.Busy || a.Receive.Source != "" || a.Snap.IsActiveOrConnecting()
}

func (a *App) updateView(c *ui.Context, p *Palette) {
	u := &a.Updates
	ui.Column(c).FillWidth().Padding(36, 56).Gap(18).Children(func() {
		ui.Text(c, "软件更新").FontSize(fsTitle2).FontWeight(700).TextColor(p.Text)
		ui.Text(c, "QuickScreen v"+u.Version+"  ·  "+u.Status).FontSize(fsBody).TextColor(p.Text2)
		sectionCard(c, func() {
			if ui.Checkbox(c, &u.Preferences.Check, "每天自动检查更新并提醒").Changed() {
				u.Action("settings")
			}
			if u.Preferences.Check && ui.Checkbox(c, &u.Preferences.Auto, "空闲时下载，退出 QuickScreen 时自动安装").Changed() {
				u.Action("settings")
			}
			ui.Text(c, "投屏期间不会自动安装。安装版更新可能需要 Windows 管理员确认。").FontSize(fsCaption).TextColor(p.Text2)
		})
		ui.Row(c).AlignItems(ui.Center).Gap(12).Children(func() {
			if !u.Working {
				if actionButton(c, btnSecondary, nil, "检查更新").Height(34).Clicked() {
					u.Action("check")
				}
				if u.Available != nil {
					if a.UpdateBusy() {
						ui.Text(c, "投屏结束后即可更新").FontSize(fsBody).TextColor(p.Text2)
					} else if u.Path != "" {
						if actionButton(c, btnPrimary, nil, "安装并重新启动").Height(34).Clicked() {
							u.Action("install")
						}
					} else if actionButton(c, btnPrimary, nil, "下载更新").Height(34).Clicked() {
						u.Action("download")
					}
				}
			}
			if actionButton(c, btnSecondary, nil, "关于与开源许可").Height(34).Clicked() {
				u.Action("licenses")
			}
			if actionButton(c, btnSecondary, nil, "获取源码").Height(34).Clicked() {
				u.Action("source")
			}
			if actionButton(c, btnSecondary, nil, "返回").Height(34).Clicked() {
				u.Visible = false
			}
		})
	})
}
