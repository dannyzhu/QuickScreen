package app

import (
	"fmt"
	"github.com/egoist/mygo/ui"
)

func (a *App) rxStatus() string {
	v := a.Receive
	if !v.Enabled {
		return "已关闭"
	}
	if v.Source != "" {
		return "正在接收 · " + v.Source
	}
	if v.Busy {
		return "正在发送"
	}
	return "等待投屏"
}
func (a *App) rxButton(c *ui.Context, title, action string) {
	c.Key("rx-" + action)
	if actionButton(c, btnSecondary, nil, title).Height(30).Clicked() {
		a.OnReceive(action, nil)
	}
}
func (a *App) rxConfigure(key string, v any) { a.OnReceive("configure", map[string]any{key: v}) }
func (a *App) rxSwitch(c *ui.Context) {
	enabled := a.Receive.Enabled
	c.Key("rx-enabled")
	if ui.Checkbox(c, &enabled, "允许接收投屏").Changed() {
		if enabled {
			a.OnReceive("start", nil)
		} else {
			a.OnReceive("stop", nil)
		}
	}
}
func (a *App) rxDisplay(c *ui.Context, p *Palette, tray bool) {
	v := a.Receive
	segmentedBar(c, "rx-mode", []segOption{{"window", "窗口"}, {"fullscreen", "全屏"}, {"pip", "画中画"}}, v.DisplayMode, func(id string) { a.rxConfigure("displayMode", id) })
	ui.Row(c).Wrap().Gap(12).Children(func() {
		on := v.Presentation == "standby"
		if ui.Checkbox(c, &on, "显示待机画面").Changed() {
			if on {
				a.rxConfigure("presentation", "standby")
			} else {
				a.rxConfigure("presentation", "silent")
			}
		}
		if ui.Checkbox(c, &v.AlwaysOnTop, "始终置顶").Changed() {
			a.rxConfigure("alwaysOnTop", v.AlwaysOnTop)
		}
		if ui.Checkbox(c, &v.Debug, "显示调试信息").Changed() {
			a.rxConfigure("debug", v.Debug)
		}
		if !tray && ui.Checkbox(c, &v.AllowDisplaySelection, "允许发送端选择目标显示器").Changed() {
			a.rxConfigure("allowDisplaySelection", v.AllowDisplaySelection)
		}
	})
}
func (a *App) trayReceiveView(c *ui.Context, p *Palette) {
	ui.Column(c).FillWidth().Background(p.BrandSoft).Border(1, p.Border).Radius(rCard).Padding(10).Gap(9).Children(func() {
		ui.Row(c).AlignItems(ui.Center).Justify(ui.SpaceBetween).Children(func() {
			if actionButton(c, btnGhost, icCast, "接收投屏").Height(28).Clicked() {
				a.trayReceiver = !a.trayReceiver
			}
			ui.Text(c, a.rxStatus()).FontSize(fsSmall).TextColor(p.BrandText)
		})
		if !a.trayReceiver {
			return
		}
		a.rxSwitch(c)
		a.rxDisplay(c, p, true)
		ui.Row(c).Gap(6).Children(func() {
			a.rxButton(c, "接收设置", "settings")
			if a.Receive.Enabled {
				a.rxButton(c, "前往接收画面", "show")
			}
		})
	})
}
func (a *App) receiveView(c *ui.Context, p *Palette) {
	v := a.Receive
	ui.Scroll(c).Grow(1).MinHeight(0).Children(func() {
		ui.Column(c).FillWidth().Padding(36, 56).Gap(18).Children(func() {
			ui.Row(c).AlignItems(ui.Center).Gap(16).Children(func() {
				ui.Icon(c, icCast).FontSize(32).TextColor(p.Brand)
				ui.Column(c).Grow(1).Gap(4).Children(func() {
					ui.Text(c, v.Name).FontSize(fsTitle2).FontWeight(700).TextColor(p.Text)
					ui.Text(c, a.rxStatus()).FontSize(fsBody).TextColor(p.Text2)
				})
				a.rxSwitch(c)
			})
			if v.Enabled {
				sectionCard(c, func() {
					ui.Row(c).AlignItems(ui.Center).Gap(16).Children(func() {
						ui.Text(c, v.Code).FontSize(24).FontWeight(700).TextColor(p.Brand)
						ui.Text(c, fmt.Sprintf("%s:%d", v.Host, v.ControlPort)).FontSize(fsBody).TextColor(p.Text)
						a.rxButton(c, "复制地址", "copy")
					})
					ui.Box(c).Height(1).Background(p.Border)
					ui.Row(c).Justify(ui.SpaceBetween).Children(func() {
						for _, item := range []struct {
							name      string
							ready, on bool
						}{{"Direct", v.DirectReady, true}, {"AirPlay", v.AirReady, v.AirPlay}, {"DLNA", v.DLNAReady, v.DLNA}} {
							label, color := "不可用", p.Warning
							if item.ready {
								label, color = "可用", p.Success
							} else if !item.on {
								label, color = "已关闭", p.Text3
							} else if item.name != "Direct" && v.RequiresPin {
								label = "PIN 已限制"
							}
							pillBadge(c, "●  "+item.name+"  "+label, p.Subtle, color, false)
						}
					})
				})
			}
			if v.Warning != "" {
				ui.Text(c, v.Warning).TextColor(p.Warning).FontSize(fsSmall)
			}
			if v.Source != "" {
				ui.Row(c).Gap(10).Wrap().Children(func() {
					if v.Source != "Direct" {
						a.rxButton(c, "暂停 / 继续", "pause")
					}
					if ui.Checkbox(c, &v.Muted, "静音").Changed() {
						a.rxConfigure("muted", v.Muted)
					}
					a.rxButton(c, "音量 −", "quieter")
					a.rxButton(c, "音量 +", "louder")
					a.rxButton(c, "手机遥控", "remote")
					a.rxButton(c, "结束接收", "end")
				})
			}
			sectionCard(c, func() {
				ui.Row(c).AlignItems(ui.Center).Gap(14).Children(func() {
					ui.Text(c, "显示器").TextColor(p.Text).FontSize(fsBody)
					labels := []string{"自动跟随接收窗口", "当前主显示器"}
					keys := []string{"auto", "primary"}
					for i, d := range v.Screens {
						labels = append(labels, v.ScreenLabel(i))
						keys = append(keys, d.ID)
					}
					a.screenLabel = "指定显示器已断开"
					for i, key := range keys {
						if key == v.OutputScreen {
							a.screenLabel = labels[i]
						}
					}
					if ui.Select(c, &a.screenLabel, labels).Grow(1).Changed() {
						for i, label := range labels {
							if label == a.screenLabel {
								a.rxConfigure("outputScreen", keys[i])
							}
						}
					}
					if v.Enabled {
						a.rxButton(c, "前往接收画面", "show")
					}
				})
				a.rxDisplay(c, p, false)
				ui.Text(c, "投屏结束后直接回到待机画面。关闭待机画面时，接收窗口自动隐藏。").FontSize(fsSmall).TextColor(p.Text2)
			})
			ui.Row(c).Gap(12).Children(func() {
				if actionButton(c, btnPrimary, nil, "在浏览器中打开设置").Height(34).Clicked() {
					a.OnReceive("settings", nil)
				}
				a.rxButton(c, "刷新状态", "refresh")
			})
			ui.Text(c, "每次启动时，接收服务默认关闭。请仅在可信网络开启接收。").FontSize(fsSmall).TextColor(p.Text2)
		})
	})
}
