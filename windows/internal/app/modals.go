package app

import (
	"fmt"
	"strings"

	"github.com/egoist/mygo/ui"
)

func (a *App) renderModals(c *ui.Context, p *Palette) {
	if a.Snap.PendingCertVerification != nil {
		a.certMismatchModal(c, p, a.Snap.PendingCertVerification)
		return
	}
	if a.Snap.SessionState.Kind == "pin_required" {
		a.pinChallengeModal(c, p)
		return
	}
	if a.quickModalOpen {
		a.quickConnectModal(c, p)
		return
	}
	if a.windowPickerOpen {
		a.windowPickerModal(c, p)
	}
}

func modalShell(c *ui.Context, p *Palette, key string, width, height float32, onBackdrop func(), body func()) {
	ui.Overlay(c, func() {
		c.Key("scrim:" + key)
		scrim := ui.Box(c).
			Fill().
			Background(p.Scrim).
			Center().
			Padding(20)

		panelClicked := false
		scrim.Children(func() {
			c.Key("panel:" + key)
			panel := ui.Column(c).
				Width(width).
				MaxWidthPercent(96).
				Background(p.Panel).
				Border(1, p.Border).
				Radius(rPanel).
				Shadow(0, 12, 32, 0, p.Shadow).
				Padding(18).
				Gap(12)
			if height > 0 {
				panel.Height(height).MaxHeightPercent(92)
			}
			panel.Children(body)
			if panel.Clicked() {
				panelClicked = true
			}
		})
		if scrim.Clicked() && !panelClicked && onBackdrop != nil {
			onBackdrop()
		}
	})
}

func (a *App) quickConnectModal(c *ui.Context, p *Palette) {
	modalShell(c, p, "quick-connect", 420, 0, func() {
		if !a.quickSubmitting {
			a.quickModalOpen = false
		}
	}, func() {
		ui.Row(c).AlignItems(ui.Center).Justify(ui.SpaceBetween).Children(func() {
			ui.Row(c).AlignItems(ui.Center).Gap(8).Children(func() {
				ui.Icon(c, icHash).FontSize(18).TextColor(p.Brand)
				ui.Text(c, "快连码 / IP 直连").FontSize(fsTitle2).FontWeight(700).TextColor(p.Text)
			})
			c.Key("qc-close")
			if actionButton(c, btnGhost, icClose, "").Size(28, 28).PaddingX(0).Clicked() && !a.quickSubmitting {
				a.quickModalOpen = false
			}
		})

		ui.Text(c, "输入电视右上角显示的 6 位快连码（如 001-0W3），或直接输入局域网 IP[:端口]（如 192.168.8.56）。").
			FontSize(fsSmall).TextColor(p.Text2)

		c.Key("qc-input")
		inp := ui.TextInput(c, &a.quickInput).
			Bind(&a.quickInputHandle).
			Placeholder("001-0W3 或 192.168.8.56:9870").
			FillWidth()
		if inp.Submitted() && !a.quickSubmitting {
			a.SubmitQuickConnect()
		}

		if strings.TrimSpace(a.quickError) != "" {
			ui.Row(c).Background(p.DangerSoft).Radius(rControl).Padding(8, 10, 8, 10).Gap(6).AlignItems(ui.Center).Children(func() {
				ui.Icon(c, icWarning).FontSize(14).TextColor(p.Danger).Shrink(0)
				ui.Text(c, a.quickError).FontSize(fsSmall).TextColor(p.Danger).Grow(1)
			})
		}

		ui.Row(c).Justify(ui.End).Gap(8).Padding(4, 0, 0, 0).Children(func() {
			c.Key("qc-cancel")
			if actionButton(c, btnSecondary, nil, "取消").Height(34).Clicked() && !a.quickSubmitting {
				a.quickModalOpen = false
			}
			c.Key("qc-test")
			if actionButton(c, btnSecondary, nil, "选择并检测").Height(34).Disabled(a.quickSubmitting || a.Snap.IsActiveOrConnecting() || strings.TrimSpace(a.quickInput) == "").Clicked() {
				a.resolveForQuality()
			}
			connectLabel := "立即连接"
			if a.quickSubmitting {
				connectLabel = "正在连接..."
			}
			c.Key("qc-submit")
			btn := actionButton(c, btnPrimary, icCast, connectLabel).Height(34)
			if a.quickSubmitting || strings.TrimSpace(a.quickInput) == "" {
				btn.Disabled(true)
			}
			if btn.Clicked() && !a.quickSubmitting {
				a.SubmitQuickConnect()
			}
		})
	})
}

func (a *App) pinChallengeModal(c *ui.Context, p *Palette) {
	devName := "目标电视"
	if a.Snap.SessionState.Device != nil {
		devName = a.Snap.SessionState.Device.DisplayName()
	}
	modalShell(c, p, "pin-challenge", 380, 0, nil, func() {
		ui.Row(c).AlignItems(ui.Center).Gap(8).Children(func() {
			ui.Icon(c, icLock).FontSize(18).TextColor(p.Brand)
			ui.Text(c, "输入电视端 4 位投屏码").FontSize(fsTitle2).FontWeight(700).TextColor(p.Text)
		})

		ui.Text(c, "请输入 "+devName+" 屏幕上显示的 4 位数字投屏码以完成配对。").
			FontSize(fsSmall).TextColor(p.Text2)

		c.Key("pin-input")
		inp := ui.TextInput(c, &a.pinInput).
			Bind(&a.pinInputHandle).
			Placeholder("4 位数字，如 1234").
			FillWidth()

		// Keep digits only and max 4 characters
		cleaned := filterDigits(a.pinInput, 4)
		if cleaned != a.pinInput {
			a.pinInput = cleaned
		}
		if inp.Submitted() && len(a.pinInput) == 4 && !a.Snap.IsSubmittingPin {
			if a.Be != nil {
				a.Be.SubmitPin(a.pinInput)
			}
		}

		if a.Snap.LastError != nil && strings.TrimSpace(*a.Snap.LastError) != "" {
			ui.Text(c, *a.Snap.LastError).FontSize(fsSmall).TextColor(p.Danger)
		}

		ui.Row(c).Justify(ui.End).Gap(8).Padding(4, 0, 0, 0).Children(func() {
			c.Key("pin-cancel")
			if actionButton(c, btnSecondary, nil, "取消连接").Height(34).Clicked() {
				a.pinInput = ""
				if a.Be != nil {
					a.Be.CancelPin()
				}
			}
			submitLabel := "确认连接"
			if a.Snap.IsSubmittingPin {
				submitLabel = "验证中..."
			}
			c.Key("pin-submit")
			btn := actionButton(c, btnPrimary, nil, submitLabel).Height(34)
			if len(a.pinInput) != 4 || a.Snap.IsSubmittingPin {
				btn.Disabled(true)
			}
			if btn.Clicked() {
				if a.Be != nil {
					a.Be.SubmitPin(a.pinInput)
				}
			}
		})
	})
}

func (a *App) certMismatchModal(c *ui.Context, p *Palette, cert *PendingCertVerification) {
	modalShell(c, p, "cert-mismatch", 480, 0, nil, func() {
		ui.Row(c).AlignItems(ui.Center).Gap(8).Children(func() {
			ui.Icon(c, icShield).FontSize(20).TextColor(p.Danger)
			ui.Text(c, "检测到电视证书指纹变更").FontSize(fsTitle2).FontWeight(700).TextColor(p.Danger)
		})

		ui.Text(c, fmt.Sprintf("目标设备 %s (%s:%d) 返回的 TLS 证书与上次信任记录不一致。若您刚重装过电视端应用或更换了设备，可选择信任新证书；否则请取消连接。",
			cert.Device.DisplayName(), cert.Device.Host, cert.Device.Port)).
			FontSize(fsSmall).TextColor(p.Text2)

		ui.Column(c).Background(p.Subtle).Border(1, p.Border).Radius(rControl).Padding(10).Gap(6).Children(func() {
			ui.Text(c, "原信任指纹 (SHA-256)").FontSize(fsCaption).FontWeight(600).TextColor(p.Text2)
			ui.Text(c, cert.ExpectedFormatted).FontSize(fsCaption).Font("monospace").TextColor(p.Text)
			ui.Box(c).Height(1).Background(p.Border)
			ui.Text(c, "当前返回指纹 (SHA-256)").FontSize(fsCaption).FontWeight(600).TextColor(p.Danger)
			ui.Text(c, cert.ActualFormatted).FontSize(fsCaption).Font("monospace").TextColor(p.Danger)
		})

		ui.Row(c).Justify(ui.End).Gap(8).Padding(4, 0, 0, 0).Children(func() {
			c.Key("cert-dismiss")
			if actionButton(c, btnSecondary, nil, "取消并断开").Height(34).Clicked() {
				a.Snap.PendingCertVerification = nil
				if a.Be != nil {
					a.Be.DismissCertVerification()
				}
			}
			c.Key("cert-retrust")
			if actionButton(c, btnDangerSolid, nil, "信任新证书并重连").Height(34).Clicked() {
				if a.Be != nil {
					a.Be.ConfirmRetrustCert()
				}
			}
		})
	})
}

func (a *App) windowPickerModal(c *ui.Context, p *Palette) {
	modalShell(c, p, "window-picker", 680, 460, func() {
		a.CancelWindowPicker()
	}, func() {
		// Header
		ui.Row(c).AlignItems(ui.Center).Justify(ui.SpaceBetween).Gap(8).Children(func() {
			ui.Row(c).AlignItems(ui.Center).Gap(8).Children(func() {
				ui.Icon(c, icWindow).FontSize(18).TextColor(p.Brand)
				ui.Text(c, "选择要共享的应用窗口").FontSize(fsTitle2).FontWeight(700).TextColor(p.Text)
			})
			ui.Row(c).AlignItems(ui.Center).Gap(6).Children(func() {
				c.Key("wp-refresh")
				if actionButton(c, btnSecondary, icRefresh, "刷新").Height(28).Clicked() {
					a.RefreshWindows()
				}
				c.Key("wp-close")
				if actionButton(c, btnGhost, icClose, "").Size(28, 28).PaddingX(0).Clicked() {
					a.CancelWindowPicker()
				}
			})
		})

		// Search field
		c.Key("wp-search")
		ui.SearchField(c, &a.windowPickerSearch).
			Bind(&a.windowSearchHandle).
			Placeholder("搜索应用名称或窗口标题...").
			FillWidth()

		// Horizontal App filter pills
		apps := distinctAppNames(a.Snap.ShareableWindows)
		ui.ScrollHorizontal(c).Shrink(0).Children(func() {
			ui.Row(c).Gap(6).Padding(0, 0, 2, 0).Children(func() {
				filterPill := func(key, label, appVal string) {
					active := a.windowPickerApp == appVal
					c.Key("wp-filter:" + key)
					b := ui.ButtonBase(c).
						Height(26).
						Radius(rPill).
						PaddingX(11).
						AlignItems(ui.Center).
						Justify(ui.Center).
						Label(label)
					bg := p.Subtle
					fg := p.Text2
					if active {
						bg = p.Brand
						fg = ui.Hex("#FFFFFF")
					} else if b.Hovered() {
						bg = p.Hover
						fg = p.Text
					}
					b.Background(bg).TextColor(fg).Children(func() {
						ui.Text(c, label).FontSize(fsCaption).FontWeight(600).SingleLine()
					})
					if b.Clicked() {
						a.windowPickerApp = appVal
					}
				}
				filterPill("all", "全部应用", "")
				for _, name := range apps {
					filterPill(name, name, name)
				}
			})
		})

		// Filtered 2-column thumbnail grid
		filtered := filterShareableWindows(a.Snap.ShareableWindows, a.windowPickerApp, a.windowPickerSearch)
		ui.Scroll(c).Grow(1).MinHeight(0).Children(func() {
			if a.windowPickerLoading && len(filtered) == 0 {
				ui.Column(c).Fill().Center().Gap(8).Padding(24).Children(func() {
					ui.Spinner(c).Size(22, 22)
					ui.Text(c, "正在扫描可共享窗口...").FontSize(fsSmall).TextColor(p.Text2)
				})
				return
			}
			if len(filtered) == 0 {
				ui.Column(c).Fill().Center().Gap(6).Padding(24).Children(func() {
					ui.Icon(c, icWindow).FontSize(26).TextColor(p.Text3)
					ui.Text(c, "没有匹配的可共享窗口").FontSize(fsBody).FontWeight(600).TextColor(p.Text2)
					ui.Text(c, "请清空搜索条件，或点击右上角「刷新」重新扫描桌面窗口。").FontSize(fsCaption).TextColor(p.Text3)
				})
				return
			}

			ui.Column(c).Gap(10).Padding(2, 2, 6, 2).Children(func() {
				for i := 0; i < len(filtered); i += 2 {
					ui.Row(c).Gap(10).AlignItems(ui.Stretch).Children(func() {
						a.windowThumbCard(c, p, filtered[i])
						if i+1 < len(filtered) {
							a.windowThumbCard(c, p, filtered[i+1])
						} else {
							ui.Box(c).Grow(1)
						}
					})
				}
			})
		})

		// Footer buttons
		ui.Row(c).AlignItems(ui.Center).Justify(ui.SpaceBetween).Padding(4, 0, 0, 0).Children(func() {
			ui.Text(c, fmt.Sprintf("共 %d 个窗口", len(filtered))).FontSize(fsCaption).TextColor(p.Text3)
			ui.Row(c).Gap(8).Children(func() {
				c.Key("wp-cancel")
				if actionButton(c, btnSecondary, nil, "取消").Height(34).Clicked() {
					a.CancelWindowPicker()
				}
				confirmLabel := "确定选择"
				if a.windowPickerConnect {
					confirmLabel = "开始共享此窗口"
				}
				c.Key("wp-confirm")
				btn := actionButton(c, btnPrimary, icCast, confirmLabel).Height(34)
				if a.windowPickerPending == nil {
					btn.Disabled(true)
				}
				if btn.Clicked() {
					a.ConfirmWindowPicker()
				}
			})
		})
	})
}

func (a *App) windowThumbCard(c *ui.Context, p *Palette, win ShareableWindowInfo) {
	selected := a.windowPickerPending != nil && *a.windowPickerPending == win.ID
	borderColor := p.Border
	borderWidth := float32(1)
	bg := p.Raised
	if selected {
		borderColor = p.Brand
		borderWidth = 2
		bg = p.BrandSoft.Mix(p.Raised, 0.55)
	}

	c.Key(fmt.Sprintf("win-card:%d", win.ID))
	card := ui.Column(c).
		Grow(1).
		MinWidth(0).
		Background(bg).
		Border(borderWidth, borderColor).
		Radius(rCard).
		Padding(8).
		Gap(7)

	card.Children(func() {
		// 16:9 Thumbnail preview box
		thumbBox := ui.Box(c).
			FillWidth().
			Height(112).
			Radius(7).
			Background(p.Subtle).
			Border(1, p.Border).
			Center().
			Clip()
		thumbBox.Children(func() {
			if bmp := a.Bitmaps.Decode(fmt.Sprintf("thumb:%d", win.ID), win.ThumbnailDataURL, 320); bmp != nil {
				ui.Image(c, bmp).Fill().Fit(ui.Contain)
			} else {
				ui.Icon(c, icWindow).FontSize(26).TextColor(p.Text3)
			}
		})

		// Metadata row with app icon + window title + dimensions
		ui.Row(c).AlignItems(ui.Center).Gap(7).Children(func() {
			if bmp := a.Bitmaps.Decode(fmt.Sprintf("appicon:%d", win.ID), win.AppIconDataURL, 32); bmp != nil {
				ui.Image(c, bmp).Size(20, 20).Radius(4).Shrink(0)
			} else {
				ui.Icon(c, icWindow).FontSize(16).TextColor(p.Brand).Shrink(0)
			}
			ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
				ui.Text(c, win.DisplayTitle()).FontSize(fsSmall).FontWeight(650).TextColor(p.Text).SingleLine()
				ui.Text(c, fmt.Sprintf("%s · %d×%d", win.AppName, win.Width, win.Height)).
					FontSize(fsCaption).TextColor(p.Text2).SingleLine()
			})
		})
	})

	if card.Clicked() {
		id := win.ID
		a.windowPickerPending = &id
	}
}

func distinctAppNames(wins []ShareableWindowInfo) []string {
	seen := map[string]bool{}
	out := make([]string, 0, len(wins))
	for _, w := range wins {
		name := strings.TrimSpace(w.AppName)
		if name == "" || seen[name] {
			continue
		}
		seen[name] = true
		out = append(out, name)
	}
	return out
}

func filterShareableWindows(wins []ShareableWindowInfo, appFilter, query string) []ShareableWindowInfo {
	q := strings.ToLower(strings.TrimSpace(query))
	out := make([]ShareableWindowInfo, 0, len(wins))
	for _, w := range wins {
		if appFilter != "" && strings.TrimSpace(w.AppName) != appFilter {
			continue
		}
		if q != "" {
			if !strings.Contains(strings.ToLower(w.Title), q) &&
				!strings.Contains(strings.ToLower(w.AppName), q) &&
				!strings.Contains(strings.ToLower(w.ExeName), q) {
				continue
			}
		}
		out = append(out, w)
	}
	return out
}

func filterDigits(s string, maxLen int) string {
	var b strings.Builder
	for _, r := range s {
		if r >= '0' && r <= '9' {
			b.WriteRune(r)
			if b.Len() >= maxLen {
				break
			}
		}
	}
	return b.String()
}
