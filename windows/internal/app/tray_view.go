package app

import (
	"fmt"
	"strings"

	"github.com/egoist/mygo/ui"
)

// TrayView renders the 336px system-tray flyout panel with explicit per-device
// Connect buttons, active-cast stop control, quick mode & audio toggles, and quit.
func (a *App) TrayView(c *ui.Context, openMain func(), openQuickCode func(), quit func()) {
	p := a.applyTheme(c)
	c.Root().Background(p.Panel)

	ui.Column(c).
		Width(336).
		Background(p.Panel).
		Padding(14).
		Gap(10).
		Children(func() {
			// Header: brand title + live status pill + open main window
			ui.Row(c).AlignItems(ui.Center).Justify(ui.SpaceBetween).Gap(8).Children(func() {
				ui.Row(c).AlignItems(ui.Center).Gap(7).Children(func() {
					ui.Box(c).Size(24, 24).Radius(6).Background(p.BrandSoft).Center().Children(func() {
						ui.Icon(c, icCast).FontSize(14).TextColor(p.Brand)
					})
					ui.Text(c, "QuickScreen").FontSize(fsTitle3).FontWeight(700).TextColor(p.Text).SingleLine()
				})

				switch a.Snap.SessionState.Kind {
				case "streaming":
					pillBadge(c, "投屏中", p.SuccessSoft, p.Success, false)
				case "connecting", "pin_required":
					pillBadge(c, "连接中", p.BrandSoft, p.BrandText, false)
				case "reconnecting_grace":
					pillBadge(c, "重连中", p.WarningSoft, p.Warning, false)
				default:
					pillBadge(c, "待机", p.Subtle, p.Text2, false)
				}
			})

			ui.Box(c).Height(1).Background(p.Border)

			if a.OnReceive != nil {
				a.trayReceiveView(c, p)
			}
			// Active session block OR quick connect device list with explicit Connect buttons
			if a.Snap.IsActiveOrConnecting() {
				devName := "电视"
				sub := "正在建立连接..."
				if st := a.Snap.SessionState; st.Session != nil {
					devName = st.Session.Device.DisplayName()
					sub = fmt.Sprintf("%d×%d @ %dfps · RTT %s",
						st.Session.Width, st.Session.Height, st.Session.FPS, a.Snap.Telemetry.CompactRttText)
				} else if st.Device != nil {
					devName = st.Device.DisplayName()
				}
				ui.Column(c).
					Background(p.SuccessSoft).
					Border(1, p.Success.Alpha(0.4)).
					Radius(rCard).
					Padding(10).
					Gap(8).
					Children(func() {
						ui.Column(c).Gap(2).Children(func() {
							ui.Text(c, devName).FontSize(fsBody).FontWeight(700).TextColor(p.Text).SingleLine()
							ui.Text(c, sub).FontSize(fsCaption).TextColor(p.Text2).SingleLine()
						})
						c.Key("tray-stop")
						if actionButton(c, btnDangerSolid, icStop, "断开投屏").
							FillWidth().
							Height(32).
							Clicked() {
							if a.Be != nil {
								a.Be.Disconnect()
							}
						}
					})
			} else {
				ui.Row(c).AlignItems(ui.Center).Justify(ui.SpaceBetween).Children(func() {
					ui.Text(c, "可用电视").FontSize(fsCaption).FontWeight(600).TextColor(p.Text2)
					c.Key("tray-quick-code")
					if actionButton(c, btnOutlineBrand, icHash, "快连码 / IP").
						Height(24).
						PaddingX(8).
						Clicked() {
						if openQuickCode != nil {
							openQuickCode()
						}
					}
				})

				if len(a.Snap.Devices) == 0 {
					ui.Box(c).Background(p.Subtle).Radius(rControl).Padding(12).Center().Children(func() {
						ui.Text(c, "未发现局域网电视，点击上方输入快连码连接").FontSize(fsCaption).TextColor(p.Text2)
					})
				} else {
					maxRows := min(len(a.Snap.Devices), 4)
					ui.Column(c).Gap(6).Children(func() {
						for i := 0; i < maxRows; i++ {
							dev := a.Snap.Devices[i]
							locked := dev.IsBusy && dev.PreemptionPolicy == "first_locked"
							c.Key("tray-dev:" + dev.ID)
							ui.Row(c).
								Background(p.Subtle).
								Border(1, p.Brand.Alpha(0.45)).
								Radius(rControl).
								Padding(8, 10, 8, 10).
								Gap(8).
								AlignItems(ui.Center).
								Children(func() {
									ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
										ui.Text(c, dev.DisplayName()).FontSize(fsSmall).FontWeight(650).TextColor(p.Text).SingleLine()
										res := dev.ResolutionSpec.CompactLabel
										if res == "" {
											res = dev.MaxResolution
										}
										meta := res
										if dev.QuickConnectCode != nil && strings.TrimSpace(*dev.QuickConnectCode) != "" {
											meta += " · " + strings.TrimSpace(*dev.QuickConnectCode)
										}
										ui.Text(c, meta).FontSize(fsCaption).TextColor(p.Text2).SingleLine()
									})

									c.Key("tray-connect:" + dev.ID)
									connectBtn := actionButton(c, btnPrimary, nil, "连接").
										Height(26).
										PaddingX(12)
									if locked {
										connectBtn.Disabled(true)
									}
									if connectBtn.Clicked() {
										a.SelectDevice(dev.ID)
										if a.Snap.SelectedMode == "app_window" && a.Snap.SelectedWindowID == nil {
											if openMain != nil {
												openMain()
											}
											a.OpenWindowPicker(true, "")
										} else if a.Be != nil {
											a.Be.ConnectDevice(dev.ID)
										}
									}
								})
						}
					})
				}
			}

			// Quick mode & audio toggles
			segmentedBar(c, "tray-mode", []segOption{
				{ID: "mirror", Label: "镜像"},
				{ID: "extend", Label: "扩展副屏"},
				{ID: "app_window", Label: "应用窗口"},
			}, a.Snap.SelectedMode, func(id string) {
				if id == "app_window" && a.Snap.SelectedWindowID == nil {
					if openMain != nil {
						openMain()
					}
				}
				a.SwitchCastMode(id)
			})

			c.Key("tray-audio")
			cb := ui.Checkbox(c, &a.audioCheckbox, "声音通过 QuickScreen 播放")
			if cb.Changed() {
				a.Snap.AudioToTvEnabled = a.audioCheckbox
				if a.Be != nil {
					a.Be.SetAudioToTv(a.audioCheckbox)
				}
			}
			if a.Snap.AudioToTvEnabled {
				a.audioQualityPicker(c, p, "tray-audio-quality")
			}

			ui.Box(c).Height(1).Background(p.Border)

			// Footer: Open Main Window + Quit
			ui.Row(c).Gap(8).Children(func() {
				c.Key("tray-open-main")
				title := "打开主窗口"
				if a.Updates.Available != nil {
					title = "打开主窗口 · 发现新版本"
				}
				if actionButton(c, btnSecondary, nil, title).
					Grow(1).
					Height(30).
					Clicked() {
					if openMain != nil {
						openMain()
					}
				}
				c.Key("tray-quit")
				if actionButton(c, btnDanger, nil, "退出").
					Height(30).
					PaddingX(14).
					Clicked() {
					if quit != nil {
						quit()
					}
				}
			})
		})
}
