package app

import (
	"fmt"
	"strings"

	"github.com/egoist/mygo/ui"
)

// View renders the main 760×600 two-column QuickScreen window.
func (a *App) View(c *ui.Context) {
	p := a.applyTheme(c)
	c.Root().Background(p.Panel)

	ui.Column(c).Fill().Background(p.Panel).Children(func() {
		if a.OnReceive != nil {
			ui.Row(c).FillWidth().Center().PaddingY(7).Children(func() {
				ui.Box(c).Width(244).Children(func() {
					label := "接收"
					if a.Receive.Enabled {
						label = "接收 · 运行中"
					}
					active := "send"
					if a.receivingTab {
						active = "receive"
					}
					segmentedBar(c, "tabs", []segOption{{"send", "发送"}, {"receive", label}}, active, func(id string) { a.Updates.Visible = false; a.receivingTab = id == "receive" })
				})
				if a.Updates.Action != nil {
					title := "软件更新"
					if a.Updates.Available != nil {
						title = "发现新版本 v" + a.Updates.Available.Version
					}
					if actionButton(c, btnGhost, nil, title).Height(30).Clicked() {
						a.Updates.Visible = !a.Updates.Visible
					}
				}
			})
			ui.Box(c).Height(1).Background(p.Border)
			if a.Updates.Visible {
				a.updateView(c, p)
				return
			}
			if a.receivingTab {
				a.receiveView(c, p)
				return
			}
		}
		ui.Row(c).Grow(1).MinHeight(0).AlignItems(ui.Stretch).Children(func() {
			a.sidebarView(c, p)
			ui.Box(c).Width(1).Shrink(0).Background(p.Border)
			a.controlPanelView(c, p)
		})
	})

	a.renderModals(c, p)
}

func (a *App) sidebarView(c *ui.Context, p *Palette) {
	ui.Column(c).
		Width(380).
		Shrink(0).
		Background(p.Panel).
		Padding(16, 16, 14, 16).
		Gap(10).
		Children(func() {
			// Header row: title + scanning subtitle on left, [# 快连码 / IP] pill on right.
			ui.Row(c).AlignItems(ui.Center).Justify(ui.SpaceBetween).Gap(8).Children(func() {
				ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
					ui.Text(c, "局域网电视").FontSize(fsTitle2).FontWeight(700).TextColor(p.Text).SingleLine()
					scanText := "正在扫描 _quickscreen._tcp..."
					if !a.Snap.IsScanning && len(a.Snap.Devices) > 0 {
						scanText = fmt.Sprintf("已发现 %d 台可用电视", len(a.Snap.Devices))
					}
					ui.Text(c, scanText).FontSize(fsCaption).TextColor(p.Text2).SingleLine()
				})
				c.Key("btn-quick-connect")
				if actionButton(c, btnOutlineBrand, icHash, "快连码 / IP").
					Height(32).
					Radius(9).
					PaddingX(10).
					Clicked() {
					a.OpenQuickConnectModal()
				}
			})

			// Scrollable TV list with generous top padding so card blue borders never clip.
			ui.Scroll(c).Grow(1).MinHeight(0).Children(func() {
				ui.Column(c).Padding(10, 2, 12, 2).Gap(10).Children(func() {
					if len(a.Snap.Devices) == 0 && len(a.Snap.OfflineFavorites) == 0 {
						ui.Column(c).
							Background(p.Subtle).
							Border(1, p.Border).
							Radius(rCard).
							Padding(20).
							Gap(6).
							AlignItems(ui.Center).
							Children(func() {
								ui.Icon(c, icTV).FontSize(26).TextColor(p.Text3)
								ui.Text(c, "正在搜寻局域网内的 QuickScreen 电视").FontSize(fsBody).FontWeight(600).TextColor(p.Text2)
								ui.Text(c, "请确保电脑与电视处于同一局域网，或点击右上角输入快连码 / IP 直连。").FontSize(fsCaption).TextColor(p.Text3)
							})
						return
					}

					for _, dev := range a.Snap.Devices {
						a.onlineDeviceCard(c, p, dev)
					}

					if len(a.Snap.OfflineFavorites) > 0 {
						ui.Box(c).Height(4)
						ui.Text(c, "离线收藏").FontSize(fsCaption).FontWeight(600).TextColor(p.Text2).Padding(0, 0, 2, 2)
						for _, fav := range a.Snap.OfflineFavorites {
							a.offlineFavoriteCard(c, p, fav)
						}
					}
				})
			})
			if a.OnReceive == nil {
				a.serverCard(c, p)
			}
		})
}

func (a *App) onlineDeviceCard(c *ui.Context, p *Palette, dev DiscoveredDevice) {
	selected := (a.Snap.SelectedDeviceID != nil && *a.Snap.SelectedDeviceID == dev.ID) ||
		(a.Snap.ResolvedTargetDeviceID != nil && *a.Snap.ResolvedTargetDeviceID == dev.ID)
	starred := a.Snap.IsStarred(dev.ID)
	lockedBusy := dev.IsBusy && dev.PreemptionPolicy == "first_locked"

	// Usable online devices always keep a crisp blue outline (never grayed out);
	// selected devices use a bolder blue border with a subtle brand tint.
	borderColor := p.Brand.Alpha(0.65)
	borderWidth := float32(1.5)
	bg := p.Raised
	if lockedBusy {
		borderColor = p.Border
		borderWidth = 1
	} else if selected {
		borderColor = p.Brand
		borderWidth = 2
		bg = p.Raised.Mix(p.Brand, 0.06)
	}

	starClicked := false
	c.Key("dev-card:" + dev.ID)
	card := ui.Box(c).
		Background(bg).
		Border(borderWidth, borderColor).
		Radius(rCard).
		Padding(11, 12, 11, 12)

	card.Children(func() {
		ui.Row(c).AlignItems(ui.Center).Gap(10).Children(func() {
			// Left TV icon badge
			iconColor := p.Brand
			if lockedBusy {
				iconColor = p.Text3
			}
			ui.Box(c).
				Size(34, 34).
				Radius(9).
				Background(iconColor.Alpha(0.10)).
				Center().
				Shrink(0).
				Children(func() {
					ui.Icon(c, icTV).FontSize(18).TextColor(iconColor)
				})

			// Middle device info column
			ui.Column(c).Grow(1).MinWidth(0).Gap(4).Children(func() {
				ui.Text(c, dev.DisplayName()).
					FontSize(fsBody).
					FontWeight(700).
					TextColor(p.Text).
					SingleLine()

				// Resolution badge (green for 4K) + monospace Quick Code badge
				ui.Row(c).AlignItems(ui.Center).Gap(5).Wrap().Children(func() {
					resLabel := dev.ResolutionSpec.CompactLabel
					if resLabel == "" {
						resLabel = dev.MaxResolution
					}
					if dev.ResolutionSpec.Supports4K {
						pillBadge(c, resLabel, p.SuccessSoft, p.Success, false)
					} else {
						pillBadge(c, resLabel, p.BrandSoft, p.BrandText, false)
					}
					if dev.QuickConnectCode != nil && strings.TrimSpace(*dev.QuickConnectCode) != "" {
						pillBadge(c, strings.TrimSpace(*dev.QuickConnectCode), p.Subtle, p.Text2, true)
					}
					if dev.RequiresPin {
						pillBadge(c, "PIN", p.WarningSoft, p.Warning, false)
					}
				})

				ui.Text(c, dev.Subtitle()).
					FontSize(fsCaption).
					TextColor(p.Text2).
					SingleLine()
			})

			// Right column: instant real-time Favorite star + online status
			ui.Column(c).AlignItems(ui.End).Gap(6).Shrink(0).Children(func() {
				starIcon := icStarOutline
				starColor := p.Text3
				starLabel := "收藏电视"
				if starred {
					starIcon = icStarFilled
					starColor = p.Star
					starLabel = "取消收藏"
				}
				c.Key("star:" + dev.ID)
				sb := ui.ButtonBase(c).
					Size(26, 26).
					Radius(6).
					Center().
					Label(starLabel)
				if sb.Hovered() {
					sb.Background(p.Hover)
				}
				sb.TextColor(starColor).Children(func() {
					ui.Icon(c, starIcon).FontSize(16)
				})
				if sb.Clicked() {
					starClicked = true
					a.ToggleFavoriteOptimistic(dev.ID)
				}

				statusColor := p.Success
				statusText := "在线"
				if lockedBusy {
					statusColor = p.Warning
					statusText = "已锁定"
				} else if dev.IsBusy {
					statusColor = p.Brand
					statusText = "投屏中"
				}
				ui.Row(c).AlignItems(ui.Center).Gap(4).Children(func() {
					ui.Box(c).Size(6, 6).Radius(rPill).Background(statusColor)
					ui.Text(c, statusText).FontSize(fsCaption).FontWeight(600).TextColor(statusColor).SingleLine()
				})
			})
		})
	})

	card.ContextMenu(func(m *ui.Menu) {
		if m.Item("检测连接质量").Disabled(a.Snap.IsActiveOrConnecting()).Chosen() {
			if a.tools.target.id == dev.ID {
				a.startQuality(false)
			} else {
				a.SelectDevice(dev.ID)
			}
		}
	})
	if card.Clicked() && !starClicked {
		a.SelectDevice(dev.ID)
	}
}

func (a *App) offlineFavoriteCard(c *ui.Context, p *Palette, fav FavoriteDeviceRecord) {
	selected := a.Snap.SelectedDeviceID != nil && *a.Snap.SelectedDeviceID == fav.ID
	borderColor := p.Border
	borderWidth := float32(1)
	if selected {
		borderColor = p.Warning
		borderWidth = 1.5
	}

	starClicked := false
	c.Key("offline-card:" + fav.ID)
	card := ui.Box(c).
		Background(p.Subtle).
		Border(borderWidth, borderColor).
		Radius(rCard).
		Padding(10, 12, 10, 12)

	card.Children(func() {
		ui.Row(c).AlignItems(ui.Center).Gap(10).Children(func() {
			ui.Box(c).
				Size(32, 32).
				Radius(8).
				Background(p.Border.Alpha(0.5)).
				Center().
				Shrink(0).
				Children(func() {
					ui.Icon(c, icTVOff).FontSize(16).TextColor(p.Text3)
				})

			ui.Column(c).Grow(1).MinWidth(0).Gap(3).Children(func() {
				ui.Text(c, fav.DisplayName()).
					FontSize(fsBody).
					FontWeight(600).
					TextColor(p.Text2).
					SingleLine()
				resLabel := fav.ResolutionSpec.CompactLabel
				if resLabel == "" {
					resLabel = fav.MaxResolution
				}
				meta := fmt.Sprintf("%s · %s:%d · 离线", resLabel, fav.Host, fav.Port)
				ui.Text(c, meta).FontSize(fsCaption).TextColor(p.Text3).SingleLine()
			})

			c.Key("star-off:" + fav.ID)
			sb := ui.ButtonBase(c).
				Size(26, 26).
				Radius(6).
				Center().
				Label("取消收藏")
			if sb.Hovered() {
				sb.Background(p.Hover)
			}
			sb.TextColor(p.Star).Children(func() {
				ui.Icon(c, icStarFilled).FontSize(16)
			})
			if sb.Clicked() {
				starClicked = true
				a.ToggleFavoriteOptimistic(fav.ID)
			}
		})
	})

	if card.Clicked() && !starClicked {
		a.SelectDevice(fav.ID)
	}
}

func (a *App) controlPanelView(c *ui.Context, p *Palette) {
	ui.Column(c).
		Grow(1).
		MinWidth(0).
		Background(p.Panel).
		Padding(14, 20, 12, 20).
		Gap(10).
		Children(func() {
			// Scrollable main settings body so nothing clips even at minimum height.
			ui.Scroll(c).Grow(1).MinHeight(0).Children(func() {
				ui.Column(c).Gap(10).Padding(0, 2, 6, 2).Children(func() {
					if d := a.Snap.DiagnosticTarget; d != nil {
						ui.Text(c, "仅网络诊断 · "+d.Host).FontSize(fsTitle2).FontWeight(700).TextColor(p.Text)
						ui.Text(c, "此设备只接收诊断数据，不支持投屏。").FontSize(fsSmall).TextColor(p.Text2)
						a.qualityCard(c, p)
						return
					}
					a.statusBanner(c, p)
					a.qualityCard(c, p)
					a.castModeCard(c, p)
					a.audioRoutingCard(c, p)
					a.profileCard(c, p)
					if a.Snap.LastError != nil && strings.TrimSpace(*a.Snap.LastError) != "" {
						ui.Row(c).
							Background(p.DangerSoft).
							Border(1, p.Danger.Alpha(0.35)).
							Radius(rControl).
							Padding(8, 10, 8, 10).
							Gap(8).
							AlignItems(ui.Center).
							Children(func() {
								ui.Icon(c, icWarning).FontSize(15).TextColor(p.Danger).Shrink(0)
								ui.Text(c, strings.TrimSpace(*a.Snap.LastError)).FontSize(fsSmall).TextColor(p.Danger).Grow(1)
							})
					}
				})
			})

			// Centered full-row large primary CTA pill button ABOVE footer.
			if a.Snap.DiagnosticTarget == nil {
				a.primaryActionRow(c, p)
			}

			// Footer row: left tray-only mode checkbox, right synchronized version label.
			a.footerRow(c, p)
		})
}

func (a *App) statusBanner(c *ui.Context, p *Palette) {
	st := a.Snap.SessionState
	switch st.Kind {
	case "streaming":
		devName := "电视"
		detail := "投屏进行中"
		if st.Session != nil {
			devName = st.Session.Device.DisplayName()
			codec := strings.ToUpper(st.Session.Codec)
			transport := strings.ToUpper(a.Snap.Telemetry.Transport)
			if transport == "" {
				transport = "UDP"
			}
			fps := int(a.Snap.Telemetry.FPS + 0.5)
			if fps <= 0 {
				fps = int(st.Session.FPS)
			}
			rtt := a.Snap.Telemetry.CompactRttText
			if rtt == "" {
				rtt = "待测"
			}
			detail = fmt.Sprintf("%d×%d @ %dfps · %s · RTT %s · %s",
				st.Session.Width, st.Session.Height, fps, codec, rtt, transport)
		}
		ui.Row(c).
			Background(p.SuccessSoft).
			Border(1, p.Success.Alpha(0.45)).
			Radius(rCard).
			Padding(10, 12, 10, 12).
			Gap(10).
			AlignItems(ui.Center).
			Children(func() {
				ui.Icon(c, icCheckCircle).FontSize(22).TextColor(p.Success).Shrink(0)
				ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
					ui.Text(c, "正在投屏至 "+devName).FontSize(fsTitle3).FontWeight(700).TextColor(p.Success).SingleLine()
					ui.Text(c, detail).FontSize(fsCaption).TextColor(p.Text2).SingleLine()
				})
			})

	case "connecting":
		devName := "目标电视"
		if st.Device != nil {
			devName = st.Device.DisplayName()
		}
		ui.Row(c).
			Background(p.BrandSoft).
			Border(1, p.Brand.Alpha(0.4)).
			Radius(rCard).
			Padding(10, 12, 10, 12).
			Gap(10).
			AlignItems(ui.Center).
			Children(func() {
				ui.Spinner(c).Size(18, 18)
				ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
					ui.Text(c, "正在连接 "+devName+"...").FontSize(fsTitle3).FontWeight(700).TextColor(p.BrandText).SingleLine()
					ui.Text(c, "正在完成 TLS 握手与编解码协商").FontSize(fsCaption).TextColor(p.Text2).SingleLine()
				})
				c.Key("btn-cancel-connect")
				if actionButton(c, btnSecondary, nil, "取消").Clicked() {
					if a.Be != nil {
						a.Be.Disconnect()
					}
				}
			})

	case "pin_required":
		devName := "目标电视"
		if st.Device != nil {
			devName = st.Device.DisplayName()
		}
		ui.Row(c).
			Background(p.BrandSoft).
			Border(1, p.Brand.Alpha(0.4)).
			Radius(rCard).
			Padding(10, 12, 10, 12).
			Gap(10).
			AlignItems(ui.Center).
			Children(func() {
				ui.Icon(c, icLock).FontSize(20).TextColor(p.BrandText).Shrink(0)
				ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
					ui.Text(c, devName+" 需要输入 4 位投屏码").FontSize(fsTitle3).FontWeight(700).TextColor(p.BrandText).SingleLine()
					ui.Text(c, "请查看电视画面上的 4 位数字并在弹窗中输入").FontSize(fsCaption).TextColor(p.Text2).SingleLine()
				})
			})

	case "reconnecting_grace":
		devName := "电视"
		if st.Session != nil {
			devName = st.Session.Device.DisplayName()
		}
		ui.Row(c).
			Background(p.WarningSoft).
			Border(1, p.Warning.Alpha(0.45)).
			Radius(rCard).
			Padding(10, 12, 10, 12).
			Gap(10).
			AlignItems(ui.Center).
			Children(func() {
				ui.Icon(c, icWarning).FontSize(20).TextColor(p.Warning).Shrink(0)
				ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
					ui.Text(c, fmt.Sprintf("网络闪断，正在重连 %s（剩余 %ds）", devName, st.RemainingSeconds)).
						FontSize(fsBody).FontWeight(700).TextColor(p.Warning).SingleLine()
					ui.Text(c, "虚拟副屏与会话状态将保留，恢复网络后自动续传").FontSize(fsCaption).TextColor(p.Text2).SingleLine()
				})
				c.Key("btn-cancel-grace")
				if actionButton(c, btnSecondary, nil, "取消重连").Clicked() {
					if a.Be != nil {
						a.Be.Disconnect()
					}
				}
			})

	case "preempted":
		by := st.By
		if strings.TrimSpace(by) == "" {
			by = "其他设备"
		}
		ui.Row(c).
			Background(p.WarningSoft).
			Border(1, p.Warning.Alpha(0.45)).
			Radius(rCard).
			Padding(10, 12, 10, 12).
			Gap(10).
			AlignItems(ui.Center).
			Children(func() {
				ui.Icon(c, icWarning).FontSize(20).TextColor(p.Warning).Shrink(0)
				ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
					ui.Text(c, "投屏已被 "+by+" 接管").FontSize(fsTitle3).FontWeight(700).TextColor(p.Warning).SingleLine()
					ui.Text(c, "当前连接已结束，您可以随时重新发起投屏").FontSize(fsCaption).TextColor(p.Text2).SingleLine()
				})
				c.Key("btn-clear-preempt")
				if actionButton(c, btnSecondary, nil, "知道了").Clicked() {
					a.Snap.SessionState = SessionState{Kind: "idle"}
					if a.Be != nil {
						a.Be.ClearPreemptedNotice()
					}
				}
			})

	default: // idle
		if a.Snap.IsSelectedDeviceOffline {
			ui.Row(c).Gap(10).AlignItems(ui.Center).Children(func() {
				ui.Icon(c, icWifiOff).FontSize(22).TextColor(p.Warning).Shrink(0)
				ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
					ui.Text(c, "所选目标电视已离线").FontSize(fsTitle3).FontWeight(700).TextColor(p.Text).SingleLine()
					ui.Text(c, "原目标电视已不可达，请在左侧重新选择目标电视或使用快连码").FontSize(fsCaption).TextColor(p.Text2)
				})
			})
		} else if target := a.Snap.ResolvedTargetDevice(); target != nil {
			resLabel := target.ResolutionSpec.CompactLabel
			if resLabel == "" {
				resLabel = target.MaxResolution
			}
			sub := fmt.Sprintf("目标分辨率 %s", resLabel)
			if target.QuickConnectCode != nil && *target.QuickConnectCode != "" {
				sub += " · 快连码 " + *target.QuickConnectCode
			}
			ui.Row(c).Gap(10).AlignItems(ui.Center).Children(func() {
				ui.Icon(c, icTV).FontSize(22).TextColor(p.Brand).Shrink(0)
				ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
					ui.Text(c, "已选择："+target.DisplayName()).FontSize(fsTitle3).FontWeight(700).TextColor(p.Text).SingleLine()
					ui.Text(c, sub).FontSize(fsCaption).TextColor(p.Text2).SingleLine()
				})
			})
		} else {
			ui.Row(c).Gap(10).AlignItems(ui.Center).Children(func() {
				ui.Icon(c, icTV).FontSize(22).TextColor(p.Brand).Shrink(0)
				ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
					ui.Text(c, "未选择目标电视").FontSize(fsTitle3).FontWeight(700).TextColor(p.Text).SingleLine()
					ui.Text(c, "请从左侧选择电视或输入快连码").FontSize(fsCaption).TextColor(p.Text2).SingleLine()
				})
			})
		}
	}
}

func (a *App) castModeCard(c *ui.Context, p *Palette) {
	ui.Column(c).Gap(6).Children(func() {
		ui.Text(c, "投屏模式").FontSize(fsSmall).FontWeight(600).TextColor(p.Text2)
		sectionCard(c, func() {
			segmentedBar(c, "cast-mode", []segOption{
				{ID: "mirror", Label: "镜像屏幕"},
				{ID: "extend", Label: "作为扩展副屏"},
				{ID: "app_window", Label: "共享应用窗口"},
			}, a.Snap.SelectedMode, func(id string) {
				a.SwitchCastMode(id)
			})

			a.receiverScreenControl(c, p)
			var is4K bool
			switch a.Snap.SelectedMode {
			case "mirror":
				a.mirrorModeControls(c, p)
				is4K = a.Snap.MirrorResolutionPreset == "4k" || a.Snap.MirrorResolutionPreset == "native"
			case "app_window":
				a.appWindowModeControls(c, p)
				is4K = a.Snap.WindowResolutionPreset == "4k"
			default:
				a.extendModeControls(c, p)
				is4K = strings.HasPrefix(a.Snap.SelectedPreset, "4k")
				if d := a.Snap.DisplayMatch; d != nil {
					m := d.selectedMode()
					is4K = m.Width > 1920 || m.Height > 1920
				}
			}
			ui.Row(c).AlignItems(ui.Center).Gap(10).Children(func() {
				ui.Text(c, "软编帧率").FontSize(fsSmall).FontWeight(600).TextColor(p.Text).Shrink(0)
				ui.Box(c).Grow(1).Children(func() {
					segmentedBar(c, "soft-fps", []segOption{
						{ID: "0", Label: "自动"}, {ID: "15", Label: "15 fps"}, {ID: "20", Label: "20 fps"},
						{ID: "24", Label: "24 fps"}, {ID: "30", Label: "30 fps"},
					}, fmt.Sprint(a.Snap.FixedFPS), func(id string) {
						fps := map[string]uint32{"15": 15, "20": 20, "24": 24, "30": 30}[id]
						a.Snap.FixedFPS = fps
						if a.Be != nil {
							a.Be.SetFixedFPS(fps)
						}
					})
				})
			})
			if a.Snap.FixedFPS != 0 {
				ui.Text(c, "固定目标受信号源和电脑性能限制，硬编不受影响。").FontSize(fsCaption).TextColor(p.Text2)
			}
			if is4K {
				a.softwareResolutionControl(c, p)
			}

			ui.Box(c).Height(1).Background(p.Border)

			// Quality tier selector (3 tiers) + dynamic bitrate description
			ui.Row(c).AlignItems(ui.Center).Gap(10).Children(func() {
				ui.Text(c, "画质档位").FontSize(fsSmall).FontWeight(600).TextColor(p.Text).Shrink(0)
				ui.Box(c).Grow(1).Children(func() {
					segmentedBar(c, "quality-tier", []segOption{
						{ID: "smooth", Label: "流畅"},
						{ID: "high", Label: "高清"},
						{ID: "ultra", Label: "超清原画"},
					}, a.Snap.QualityTier, func(id string) {
						a.Snap.QualityTier = id
						if a.Be != nil {
							a.Be.UpdateQualityTier(id)
						}
					})
				})
			})
			desc := strings.TrimSpace(a.Snap.QualityDetailDescription)
			if desc == "" {
				desc = "均衡高画质（兼顾清晰度与流畅度）"
			}
			ui.Text(c, desc).FontSize(fsCaption).TextColor(p.Text2)
		})
	})
}

func (a *App) extendModeControls(c *ui.Context, p *Palette) {
	// Driverless guidance banner when IddCx VDD is not installed
	if a.Snap.VddStatus.Kind == "vmware_tools" {
		ui.Text(c, "使用 VMware Tools 临时扩展单屏桌面，无需安装驱动。两个屏幕可能并排显示在虚拟机窗口中，电视只接收新增的副屏。").
			FontSize(fsCaption).TextColor(p.Text2)
	} else if !a.Snap.VddStatus.canExtend() {
		ui.Column(c).
			Background(p.WarningSoft).
			Border(1, p.Warning.Alpha(0.4)).
			Radius(rControl).
			Padding(10).
			Gap(6).
			Children(func() {
				ui.Row(c).AlignItems(ui.Center).Gap(6).Children(func() {
					ui.Icon(c, icWarning).FontSize(15).TextColor(p.Warning).Shrink(0)
					ui.Text(c, "虚拟副屏驱动尚未就绪").FontSize(fsSmall).FontWeight(700).TextColor(p.Warning)
				})
				msg := "扩展副屏需要虚拟显示器驱动。安装或修复会尝试启用或重启已有的同型号设备。镜像和窗口共享无需安装。"
				if a.Snap.VddStatus.Kind == "error" && strings.TrimSpace(a.Snap.VddStatus.Message) != "" {
					msg = a.Snap.VddStatus.Message
				}
				ui.Text(c, msg).FontSize(fsCaption).TextColor(p.Text2)
				ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
					c.Key("btn-install-vdd")
					installLbl := "安装或修复虚拟副屏驱动"
					if a.installingVdd {
						installLbl = "请确认管理员权限…"
					}
					instBtn := actionButton(c, btnPrimary, nil, installLbl).Height(28)
					if a.installingVdd {
						instBtn.Disabled(true)
					}
					if instBtn.Clicked() {
						a.InstallVdd()
					}
					c.Key("btn-refresh-vdd")
					refBtn := actionButton(c, btnSecondary, icRefresh, "刷新状态").Height(28)
					if a.installingVdd {
						refBtn.Disabled(true)
					}
					if refBtn.Clicked() {
						if a.Be != nil {
							a.Be.RefreshVddStatus()
						}
					}
				})
			})
	}

	ui.Text(c, "虚拟副屏清晰度").FontSize(fsCaption).FontWeight(600).TextColor(p.Text2)
	if a.Snap.DisplayMatch != nil {
		a.matchedDisplayControls(c, p)
		return
	}
	if a.Snap.VddStatus.Kind == "vmware_tools" && a.Snap.IsActiveOrConnecting() {
		ui.Text(c, ExtendPresetLabel(a.Snap.SelectedPreset)+"，停止投屏后可修改").FontSize(fsCaption).TextColor(p.Text2)
		return
	}
	presets := a.Snap.SupportedExtendPresets
	if len(presets) == 0 {
		presets = []string{"1080p60"}
	}
	labels := make([]string, len(presets))
	labelToID := make(map[string]string, len(presets))
	for i, id := range presets {
		lbl := ExtendPresetLabel(id)
		labels[i] = lbl
		labelToID[lbl] = id
	}
	if _, ok := labelToID[a.extendPresetChoice]; !ok {
		a.extendPresetChoice = labels[0]
	}
	c.Key("sel-extend-preset")
	sel := ui.Select(c, &a.extendPresetChoice, labels).FillWidth()
	if sel.Changed() {
		if id, ok := labelToID[a.extendPresetChoice]; ok && id != a.Snap.SelectedPreset {
			a.Snap.SelectedPreset = id
			if a.Be != nil {
				a.Be.UpdateExtendPreset(id)
			}
		}
	}
	if a.Snap.VddStatus.Kind == "vmware_tools" {
		ui.Text(c, "缩放比例由 Windows 控制。投屏时请保持虚拟机窗口大小不变，停止后将尝试恢复单屏。").FontSize(fsCaption).TextColor(p.Text2)
		return
	}
	ui.Text(c, "4K HiDPI 以 2× 缩放渲染并输出 4K 画面，文字锐利、字号适中；4K 原生 1:1 视野最大但界面偏小。清晰度已自动匹配目标电视上限。").
		FontSize(fsCaption).TextColor(p.Text2)
}

func (a *App) softwareResolutionControl(c *ui.Context, p *Palette) {
	c.Key("chk-auto-reduce-resolution")
	if ui.Checkbox(c, &a.autoReduceCheckbox, "软编时自动调整分辨率").Changed() {
		a.Snap.AutoReduceResolution = a.autoReduceCheckbox
		if a.Be != nil {
			a.Be.SetAutoReduceResolution(a.autoReduceCheckbox)
		}
	}
	hint := "保留所选分辨率，自动模式可降低帧率。"
	if a.autoReduceCheckbox {
		hint = "持续过载时可降至 1080p。关闭后恢复所选分辨率。"
	}
	ui.Text(c, hint).FontSize(fsCaption).TextColor(p.Text2)
}

func (a *App) mirrorModeControls(c *ui.Context, p *Palette) {
	// Physical monitor selector
	ui.Row(c).AlignItems(ui.Center).Justify(ui.SpaceBetween).Children(func() {
		ui.Text(c, "镜像显示器").FontSize(fsCaption).FontWeight(600).TextColor(p.Text2)
		c.Key("btn-refresh-displays")
		if actionButton(c, btnGhost, icRefresh, "刷新").Height(22).PaddingX(6).Clicked() {
			if a.Be != nil {
				a.Be.RefreshDisplays()
			}
		}
	})
	if len(a.Snap.PhysicalDisplays) > 0 {
		labels := make([]string, len(a.Snap.PhysicalDisplays))
		labelToID := make(map[string]uint32, len(a.Snap.PhysicalDisplays))
		for i, d := range a.Snap.PhysicalDisplays {
			lbl := displayOptionLabel(d)
			labels[i] = lbl
			labelToID[lbl] = d.ID
		}
		if _, ok := labelToID[a.mirrorDisplayLabel]; !ok {
			a.mirrorDisplayLabel = labels[0]
		}
		c.Key("sel-mirror-display")
		sel := ui.Select(c, &a.mirrorDisplayLabel, labels).FillWidth()
		if sel.Changed() {
			if id, ok := labelToID[a.mirrorDisplayLabel]; ok {
				idCopy := id
				a.Snap.SelectedMirrorDisplayID = &idCopy
				if a.Be != nil {
					a.Be.SelectMirrorDisplay(id)
				}
			}
		}
	} else {
		ui.Text(c, "未检测到可用显示器").FontSize(fsSmall).TextColor(p.Warning)
	}
	if a.Snap.IsSelectedMirrorDisplayMissing {
		ui.Text(c, "原选定的显示器已断开，请重新选择显示器。").FontSize(fsCaption).TextColor(p.Warning)
	}

	// Strictly 2 non-stretching aspect ratio options
	ui.Text(c, "画面比例").FontSize(fsCaption).FontWeight(600).TextColor(p.Text2)
	segmentedBar(c, "mirror-aspect", []segOption{
		{ID: "keep_native", Label: "保持原屏比例"},
		{ID: "fit_16x9", Label: "适配电视 16:9"},
	}, a.Snap.MirrorAspectMode, func(id string) {
		a.Snap.MirrorAspectMode = id
		if a.Be != nil {
			a.Be.UpdateMirrorAspectMode(id)
		}
	})
	if a.Snap.MirrorAspectMode == "fit_16x9" {
		ui.Text(c, "自动将电脑输出切换为 16:9 原生比例以满屏适配电视，画面无拉伸变形，断开投屏自动恢复原分辨率。").
			FontSize(fsCaption).TextColor(p.Text2)
	} else {
		ui.Text(c, "按电脑当前屏幕原始比例无拉伸投屏，电视端按等比居中显示。").
			FontSize(fsCaption).TextColor(p.Text2)
	}

	// Resolution preset clamped <= TV max_res
	ui.Text(c, "镜像清晰度").FontSize(fsCaption).FontWeight(600).TextColor(p.Text2)
	presets := a.Snap.SupportedMirrorPresets
	if len(presets) == 0 {
		presets = []string{"1080p"}
	}
	labels := make([]string, len(presets))
	labelToID := make(map[string]string, len(presets))
	for i, id := range presets {
		lbl := ResolutionPresetLabel(id)
		labels[i] = lbl
		labelToID[lbl] = id
	}
	if _, ok := labelToID[a.mirrorResChoice]; !ok {
		a.mirrorResChoice = labels[0]
	}
	c.Key("sel-mirror-res")
	selRes := ui.Select(c, &a.mirrorResChoice, labels).FillWidth()
	if selRes.Changed() {
		if id, ok := labelToID[a.mirrorResChoice]; ok && id != a.Snap.MirrorResolutionPreset {
			a.Snap.MirrorResolutionPreset = id
			if a.Be != nil {
				a.Be.UpdateMirrorResolutionPreset(id)
			}
		}
	}
}

func (a *App) appWindowModeControls(c *ui.Context, p *Palette) {
	ui.Text(c, "当前共享窗口").FontSize(fsCaption).FontWeight(600).TextColor(p.Text2)
	win := a.Snap.SelectedWindow()
	ui.Row(c).
		Background(p.Raised).
		Border(1, p.Border).
		Radius(rControl).
		Padding(9, 10, 9, 10).
		Gap(10).
		AlignItems(ui.Center).
		Children(func() {
			if win != nil {
				if bmp := a.Bitmaps.Decode(fmt.Sprintf("appicon:%d", win.ID), win.AppIconDataURL, 40); bmp != nil {
					ui.Image(c, bmp).Size(28, 28).Radius(6).Shrink(0)
				} else {
					ui.Box(c).Size(28, 28).Radius(6).Background(p.BrandSoft).Center().Shrink(0).Children(func() {
						ui.Icon(c, icWindow).FontSize(15).TextColor(p.Brand)
					})
				}
				ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
					ui.Text(c, win.DisplayTitle()).FontSize(fsSmall).FontWeight(650).TextColor(p.Text).SingleLine()
					ui.Text(c, fmt.Sprintf("%s · %d×%d", win.AppName, win.Width, win.Height)).
						FontSize(fsCaption).TextColor(p.Text2).SingleLine()
				})
				c.Key("btn-change-window")
				if actionButton(c, btnSecondary, nil, "更换窗口…").Height(28).Clicked() {
					a.OpenWindowPicker(false, "")
				}
			} else {
				ui.Box(c).Size(28, 28).Radius(6).Background(p.Subtle).Center().Shrink(0).Children(func() {
					ui.Icon(c, icWindow).FontSize(15).TextColor(p.Text3)
				})
				ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
					ui.Text(c, "尚未选择共享窗口").FontSize(fsSmall).FontWeight(600).TextColor(p.Text2).SingleLine()
					ui.Text(c, "仅采集所选窗口画面，其他桌面内容与通知不会暴露").FontSize(fsCaption).TextColor(p.Text3).SingleLine()
				})
				c.Key("btn-pick-window")
				if actionButton(c, btnPrimary, nil, "选择窗口…").Height(28).Clicked() {
					a.OpenWindowPicker(false, "")
				}
			}
		})

	ui.Text(c, "窗口共享清晰度").FontSize(fsCaption).FontWeight(600).TextColor(p.Text2)
	presets := a.Snap.SupportedWindowPresets
	if len(presets) == 0 {
		presets = []string{"1080p"}
	}
	labels := make([]string, len(presets))
	labelToID := make(map[string]string, len(presets))
	for i, id := range presets {
		lbl := ResolutionPresetLabel(id)
		labels[i] = lbl
		labelToID[lbl] = id
	}
	if _, ok := labelToID[a.windowResChoice]; !ok {
		a.windowResChoice = labels[0]
	}
	c.Key("sel-window-res")
	selRes := ui.Select(c, &a.windowResChoice, labels).FillWidth()
	if selRes.Changed() {
		if id, ok := labelToID[a.windowResChoice]; ok && id != a.Snap.WindowResolutionPreset {
			a.Snap.WindowResolutionPreset = id
			if a.Be != nil {
				a.Be.UpdateWindowResolutionPreset(id)
			}
		}
	}
}

var audioTiers = [...]struct {
	hz    uint32
	label string
}{
	{16000, "16 kHz · 48 kbps"},
	{24000, "24 kHz · 80 kbps（默认）"},
	{32000, "32 kHz 等效 · 112 kbps"},
	{48000, "48 kHz · 160 kbps"},
}

func audioQualityLabel(hz uint32) string {
	for _, tier := range audioTiers {
		if tier.hz == hz {
			return tier.label
		}
	}
	return audioTiers[1].label
}

func (a *App) selectAudioQuality(label string) {
	for _, tier := range audioTiers {
		if tier.label != label || a.Snap.AudioQualityHz == tier.hz {
			continue
		}
		a.Snap.AudioQualityHz = tier.hz
		a.audioQualityChoice = tier.label
		if a.Be != nil {
			a.Be.SetAudioQuality(tier.hz)
		}
		return
	}
}

func (a *App) audioQualityPicker(c *ui.Context, p *Palette, key string) {
	labels := make([]string, len(audioTiers))
	for i, tier := range audioTiers {
		labels[i] = tier.label
	}
	ui.Text(c, "音质（双声道）").FontSize(fsCaption).FontWeight(600).TextColor(p.Text2)
	c.Key(key)
	if ui.Select(c, &a.audioQualityChoice, labels).FillWidth().Changed() {
		a.selectAudioQuality(a.audioQualityChoice)
	}
	if a.Snap.AudioQualityHz == 32000 {
		ui.Text(c, "32 kHz 等效采用 48 kHz 编码，音频带宽限制为 16 kHz。").FontSize(fsCaption).TextColor(p.Text2)
	}
}

func (a *App) audioRoutingCard(c *ui.Context, p *Palette) {
	ui.Column(c).Gap(6).Children(func() {
		ui.Text(c, "音频路由").FontSize(fsSmall).FontWeight(600).TextColor(p.Text2)
		sectionCard(c, func() {
			c.Key("chk-audio-to-tv")
			cb := ui.Checkbox(c, &a.audioCheckbox, "声音通过 QuickScreen 播放")
			if cb.Changed() {
				a.Snap.AudioToTvEnabled = a.audioCheckbox
				if a.Be != nil {
					a.Be.SetAudioToTv(a.audioCheckbox)
				}
			}

			if !a.Snap.AudioToTvEnabled {
				ui.Text(c, "仅共享画面，声音留在电脑本机输出。").FontSize(fsCaption).TextColor(p.Text2)
				return
			}
			a.audioQualityPicker(c, p, "sel-audio-quality")
			if a.Snap.SelectedMode == "app_window" {
				ui.Text(c, "仅采集所选应用进程树声音（隐私保护：绝不采集其他应用或系统通知音）。").
					FontSize(fsCaption).TextColor(p.Text2)
				if a.Snap.AudioShareStatus.Kind == "video_only_silent" && a.Snap.AudioShareStatus.Reason != "" {
					ui.Text(c, "提示："+a.Snap.AudioShareStatus.Reason).FontSize(fsCaption).TextColor(p.Warning)
				}
			} else {
				ui.Text(c, "将系统音频传输至电视播放，投屏期间自动静音电脑扬声器并在断开或异常退出后自动恢复。").
					FontSize(fsCaption).TextColor(p.Text2)
				c.Key("chk-dual-audio")
				cbDual := ui.Checkbox(c, &a.dualAudioCheckbox, "电脑与电视同时发声（高级）")
				if cbDual.Changed() {
					a.Snap.DualAudioEnabled = a.dualAudioCheckbox
					if a.Be != nil {
						a.Be.SetDualAudio(a.dualAudioCheckbox)
					}
				}
			}
		})
	})
}

func (a *App) primaryActionRow(c *ui.Context, p *Palette) {
	label := "输入快连码连接"
	icon := icCast
	danger := false
	disabled := false

	switch {
	case a.Snap.IsActiveOrConnecting():
		danger = true
		icon = icStop
		if a.Snap.SessionState.Kind == "streaming" {
			label = "停止投屏"
		} else {
			label = "取消连接"
		}
	case a.Snap.SelectedMode == "extend" && !a.Snap.VddStatus.canExtend():
		if a.installingVdd {
			label = "正在安装或修复虚拟副屏驱动…"
			disabled = true
		} else {
			label = "安装或修复虚拟副屏驱动"
		}
	case a.Snap.IsSelectedDeviceOffline:
		label = "目标已离线，请重选"
		disabled = true
	case a.Snap.ResolvedTargetDevice() == nil:
		label = "输入快连码连接"
	case a.Snap.SelectedMode == "app_window" && a.Snap.SelectedWindowID == nil:
		label = "选择共享窗口并开始投屏"
	default:
		target := a.Snap.ResolvedTargetDevice()
		switch a.Snap.SelectedMode {
		case "mirror":
			label = "开始镜像至 " + target.DisplayName()
		case "app_window":
			label = "共享窗口至 " + target.DisplayName()
		default:
			label = "开始扩展副屏至 " + target.DisplayName()
			if a.Snap.VddStatus.Kind == "vmware_tools" {
				label = "用 VMware Tools 扩展至 " + target.DisplayName()
			}
		}
	}

	ui.Row(c).FillWidth().Justify(ui.Center).Padding(4, 0, 2, 0).Children(func() {
		c.Key("btn-primary-cta")
		if primaryActionPill(c, icon, label, danger, disabled).
			FillWidth().
			Clicked() {
			a.TriggerPrimaryAction()
		}
	})
}

func (a *App) footerRow(c *ui.Context, p *Palette) {
	ui.Row(c).AlignItems(ui.Center).Justify(ui.SpaceBetween).Padding(2, 0, 0, 0).Children(func() {
		c.Key("chk-tray-only")
		cb := ui.Checkbox(c, &a.trayOnlyCheckbox, "纯托盘模式")
		if cb.Changed() {
			a.Snap.TrayOnlyMode = a.trayOnlyCheckbox
			if a.Be != nil {
				a.Be.SetTrayOnlyMode(a.trayOnlyCheckbox)
			}
			if a.Host != nil {
				a.Host.SetSkipTaskbar(a.trayOnlyCheckbox)
			}
		}

		c.Key("chk-performance")
		if ui.Checkbox(c, &a.performanceCheckbox, "详细诊断日志").Changed() {
			if err := setPerformanceEnabled(a.performanceCheckbox); err != nil {
				a.performanceCheckbox = performanceEnabled()
				message := "无法更改诊断日志设置。" + err.Error()
				a.Snap.LastError = &message
			}
		}
		c.Key("btn-open-performance")
		if actionButton(c, btnSecondary, nil, "日志目录").Height(24).Clicked() {
			if err := openPerformanceDir(); err != nil {
				message := "无法打开诊断日志目录。" + err.Error()
				a.Snap.LastError = &message
			}
		}
		ver := strings.TrimSpace(a.Snap.AppVersion)
		if ver == "" {
			ver = "1.0.25"
		}
		ui.Text(c, "v"+ver).FontSize(fsCaption).TextColor(p.Text3).SingleLine()
	})
}
