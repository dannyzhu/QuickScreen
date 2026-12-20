package app

import (
	"fmt"
	"strings"

	"github.com/egoist/mygo/ui"
)

func (a *App) serverCard(c *ui.Context, p *Palette) {
	s := &a.tools
	sectionCard(c, func() {
		ui.Row(c).AlignItems(ui.Center).Gap(6).Wrap().Children(func() {
			label, action := "开启", "start"
			if s.serverOn {
				label, action = "关闭", "stop"
			}
			ui.Text(c, "本机接收 · 诊断服务").FontSize(fsSmall).FontWeight(600).TextColor(p.Text).Grow(1)
			c.Key("server-toggle")
			if actionButton(c, btnOutlineBrand, nil, label).Height(26).Disabled(s.serverPending).Clicked() {
				a.server(action)
			}
			c.Key("server-settings")
			if actionButton(c, btnSecondary, nil, "设置").Height(26).Disabled(s.serverPending).Clicked() {
				a.server("settings")
			}
			c.Key("server-status")
			if actionButton(c, btnGhost, icRefresh, "").Size(24, 24).PaddingX(0).Disabled(s.serverPending).Clicked() {
				a.server("status")
			}
		})
		message := s.serverMessage
		if message == "" {
			message = "每次启动默认关闭。仅支持网络诊断，不显示投屏画面。"
			if s.serverOn {
				message = "运行中 · 仅支持网络诊断"
			}
		}
		ui.Text(c, message).FontSize(fsCaption).TextColor(p.Text2)
	})
}

func (a *App) qualityCard(c *ui.Context, p *Palette) {
	s := &a.tools
	if s.target.id == "" {
		return
	}
	sectionCard(c, func() {
		ui.Row(c).AlignItems(ui.Center).Gap(6).Wrap().Children(func() {
			ui.Text(c, "连接质量").FontSize(fsSmall).FontWeight(600).TextColor(p.Text).Grow(1)
			if s.running {
				c.Key("cancel-quality")
				if actionButton(c, btnSecondary, nil, "取消检测").Height(26).Clicked() {
					a.cancelQuality()
					s.report = qualityResult{Summary: "检测已取消。"}
				}
			} else {
				c.Key("quick-quality")
				if actionButton(c, btnSecondary, icRefresh, "快速检测").Height(26).Clicked() {
					a.startQuality(false)
				}
				c.Key("full-quality")
				label := "完整检测"
				if s.report.LocalOnly {
					label = "本机编码检测"
				}
				if actionButton(c, btnOutlineBrand, nil, label).Height(26).Disabled(s.target.busy || !s.report.Reachable || !s.report.CanTest).Clicked() {
					s.fullPrompt = true
				}
			}
		})
		message := s.report.Summary
		if s.running {
			message = "正在检测…"
		}
		ui.Text(c, message).FontSize(fsCaption).TextColor(p.Text2)
		if s.report.Detail != "" {
			label := "查看分项"
			if s.details {
				label = "收起分项"
			}
			c.Key("quality-details")
			if actionButton(c, btnGhost, nil, label).Height(23).PaddingX(2).Clicked() {
				s.details = !s.details
			}
			if s.details {
				ui.Text(c, s.report.Detail).FontSize(fsCaption).TextColor(p.Text2)
			}
		}
		if s.fullPrompt {
			notice := "最长 20 秒，最多 64 MiB，峰值 50 Mbps。只编码静音合成图，不读取桌面。"
			if s.report.LocalOnly {
				notice = "最长 20 秒。仅在本机编码静音合成图，不读取桌面，不发送测试媒体。"
			}
			ui.Text(c, notice).FontSize(fsSmall).TextColor(p.Text)
			if s.report.RequiresPIN {
				c.Key("quality-pin")
				ui.TextInput(c, &s.pin).Password().Placeholder("输入接收端 PIN").FillWidth()
			}
			ui.Row(c).Gap(6).Children(func() {
				c.Key("dismiss-quality")
				if actionButton(c, btnGhost, nil, "取消").Clicked() {
					a.cancelQuality()
				}
				c.Key("run-quality")
				if actionButton(c, btnPrimary, nil, "开始检测").Disabled(s.report.RequiresPIN && len(s.pin) != 4).Clicked() {
					a.startQuality(true)
				}
			})
		}
		if s.report.SuggestedHeight > 0 || s.report.SuggestedFPS > 0 {
			hint := "建议"
			if s.report.SuggestedHeight > 0 {
				hint += fmt.Sprintf(" %dp", s.report.SuggestedHeight)
			}
			if s.report.SuggestedFPS > 0 {
				hint += fmt.Sprintf(" %d fps", s.report.SuggestedFPS)
			}
			ui.Text(c, hint+" · 应用后仍需手动开始投屏").FontSize(fsCaption).TextColor(p.Text)
			ui.Row(c).Gap(6).Wrap().Children(func() {
				c.Key("quality-once")
				if actionButton(c, btnSecondary, nil, "仅本次使用").Disabled(s.pending).Clicked() {
					a.profile("once")
				}
				if a.canSaveProfile() {
					c.Key("quality-save")
					if actionButton(c, btnOutlineBrand, nil, "保存建议到此设备").Disabled(s.pending).Clicked() {
						a.profile("recommend")
					}
				}
				c.Key("quality-ignore")
				if actionButton(c, btnGhost, nil, "忽略").Clicked() {
					s.report.SuggestedFPS = 0
					s.report.SuggestedHeight = 0
				}
			})
		}
	})
}

func (a *App) canSaveProfile() bool {
	switch a.Snap.ProfileStatus {
	case "enabled", "disabled", "none":
		return true
	}
	return false
}

func (a *App) profileCard(c *ui.Context, p *Palette) {
	s := &a.tools
	if s.target.id == "" {
		return
	}
	status := a.Snap.ProfileStatus
	sectionCard(c, func() {
		header := "设备投屏设置"
		if status == "enabled" {
			header += " · 已记住"
		} else if status == "disabled" {
			header += " · 已停用"
		}
		ui.Text(c, header).FontSize(fsSmall).FontWeight(600).TextColor(p.Text)
		switch status {
		case "unverified":
			ui.Text(c, "当前仅临时调整。请通过普通投屏确认设备身份，或重新选择已识别的设备。").FontSize(fsCaption).TextColor(p.Text2)
		case "blocked":
			ui.Text(c, "目标身份不一致，已暂停使用此设备的设置。请重新识别目标。").FontSize(fsCaption).TextColor(p.Warning)
		case "changed":
			ui.Text(c, "设备身份已变化，原设置已暂停。请确认身份后清除旧配置。").FontSize(fsCaption).TextColor(p.Warning)
		default:
			ui.Text(c, "更改仅用于本次，保存后下次选择同一设备时生效。").FontSize(fsCaption).TextColor(p.Text2)
		}
		if s.profilePrompt {
			if d := a.Snap.ResolvedTargetDevice(); d != nil {
				ui.Text(c, "将为「"+d.DisplayName()+"」保存模式、各模式清晰度、缩放、帧率、画质、自动调整、比例与声音。不保存具体窗口。").FontSize(fsSmall).TextColor(p.Text)
			}
			ui.Row(c).Gap(6).Children(func() {
				c.Key("cancel-profile")
				if actionButton(c, btnGhost, nil, "取消").Clicked() {
					s.profilePrompt = false
				}
				c.Key("confirm-profile")
				if actionButton(c, btnPrimary, nil, "保存到此设备").Clicked() {
					a.profile("save")
				}
			})
		} else {
			ui.Row(c).Gap(6).Wrap().Children(func() {
				if a.canSaveProfile() {
					label := "记住此设备的投屏设置"
					if status == "enabled" || status == "disabled" {
						label = "保存到此设备"
					}
					c.Key("save-profile")
					if actionButton(c, btnOutlineBrand, nil, label).Height(26).Disabled(s.pending).Clicked() {
						s.profilePrompt = true
					}
				}
				if status == "enabled" || status == "disabled" {
					label, action := "停用记忆", "disable"
					if status == "disabled" {
						label, action = "启用记忆", "enable"
					}
					c.Key("toggle-profile")
					if actionButton(c, btnSecondary, nil, label).Height(26).Disabled(s.pending).Clicked() {
						a.profile(action)
					}
				}
				if status == "enabled" || status == "disabled" || status == "changed" {
					c.Key("reset-profile")
					if actionButton(c, btnGhost, nil, "恢复全局默认").Height(26).Disabled(s.pending).Clicked() {
						a.profile("reset")
					}
				}
			})
		}
		if strings.TrimSpace(s.profileError) != "" {
			ui.Text(c, s.profileError).FontSize(fsCaption).TextColor(p.Danger)
		} else if a.Snap.ProfileNotice != "" {
			ui.Text(c, a.Snap.ProfileNotice).FontSize(fsCaption).TextColor(p.Text2)
		}
	})
}
