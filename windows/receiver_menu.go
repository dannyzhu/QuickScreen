package main

import (
	"fmt"
	"github.com/egoist/mygo"
	"quickscreen/internal/receiver"
)

type receiveAction func(string, map[string]any)

func outputMenu(v receiver.State, send receiveAction) []*mygo.MenuItem {
	type item = mygo.MenuItem
	var out []*item
	add := func(label, action string, params map[string]any) *item {
		return &item{Label: label, Click: func(*item, *mygo.Window) { send(action, params) }}
	}
	checked := func(i *item, on bool) *item { i.Type = mygo.MenuItemCheckbox; i.Checked = on; return i }
	conf := func(label, key string, on bool) *item {
		return checked(add(label, "configure", map[string]any{key: !on}), on)
	}
	media := func(label, key string, value any) *item {
		return add(label, "playback", map[string]any{"action": key, "value": fmt.Sprint(value)})
	}
	sep := func() { out = append(out, &item{Type: mygo.MenuItemSeparator}) }
	if v.OnDemand {
		toggle := "暂停"
		if v.Media.Paused {
			toggle = "继续"
		}
		out = append(out, add(toggle, "pause", nil), media("快退 10 秒", "skip", -10), media("快进 10 秒", "skip", 10))
	}
	if v.Source != "" {
		vol := &item{Label: "音量"}
		for i := 0; i <= 100; i += 10 {
			vol.Submenu = append(vol.Submenu, checked(add(fmt.Sprintf("%d%%", i), "configure", map[string]any{"volume": i, "muted": false}), v.Volume == i))
		}
		out = append(out, conf("静音", "muted", v.Muted), vol, add("手机遥控", "remote", nil))
		sep()
	}
	if v.OnDemand {
		speed := &item{Label: "播放速度"}
		for _, rate := range []float64{1, 1.25, 1.5, 1.75, 2} {
			speed.Submenu = append(speed.Submenu, checked(media(fmt.Sprint(rate)+"×", "rate", rate), v.Media.Rate == rate))
		}
		quality := &item{Label: "视频轨道（清晰度上限）"}
		if v.Media.FixedTracks {
			quality.Label = "视频轨道"
		}
		quality.Submenu = append(quality.Submenu, checked(media("自动", "height", 0), v.Media.QualityHeight == 0))
		for _, h := range v.Media.Qualities {
			label := fmt.Sprint(h) + "p"
			if h == 2160 {
				label += "（4K）"
			}
			quality.Submenu = append(quality.Submenu, checked(media(label, "height", h), v.Media.QualityHeight == h))
		}
		sub := &item{Label: "字幕"}
		sub.Submenu = append(sub.Submenu, checked(media("关闭", "subtitle", -1), v.Media.SubtitleID <= 0))
		for i, t := range v.Media.Subtitles {
			sub.Submenu = append(sub.Submenu, checked(media(t.Label, "subtitle", i), v.Media.SubtitleID == t.ID))
		}
		options := func(title, key string, current any, labels []string, values ...any) *item {
			menu := &item{Label: title}
			for i, value := range values {
				menu.Submenu = append(menu.Submenu, checked(add(labels[i], "configure", map[string]any{key: value}), current == value))
			}
			return menu
		}
		sub.Submenu = append(sub.Submenu, options("字体", "subtitleFont", v.SubtitleFont, []string{"自动", "无衬线", "衬线", "等宽"}, "auto", "sans", "serif", "mono"), options("大小", "subtitleSize", v.SubtitleSize, []string{"75%", "100%", "125%", "150%"}, 75, 100, 125, 150), options("效果", "subtitleEffect", v.SubtitleEffect, []string{"默认", "无", "描边", "阴影", "背景"}, "default", "none", "outline", "shadow", "background"))
		dp := v.SubtitleBottomDp
		gap := &item{Label: "底部间距"}
		adjust := func(label string, value int) *item {
			option := add(label, "configure", map[string]any{"subtitleBottomDp": value})
			option.Disabled = value < 0 || value > 100
			return option
		}
		gap.Submenu = []*item{
			{Label: fmt.Sprintf("当前 %d dp", dp), Disabled: true},
			adjust("增加 1 dp", dp+1), adjust("减少 1 dp", dp-1), adjust("恢复默认（3 dp）", 3),
		}
		sub.Submenu = append(sub.Submenu, gap)
		out = append(out, speed, quality, sub, options("画面比例", "aspect", v.Aspect, []string{"适应", "填满", "拉伸"}, "fit", "fill", "stretch"))
		sep()
	}
	for i, m := range []string{"pip", "window", "fullscreen"} {
		out = append(out, checked(add([]string{"画中画", "窗口", "全屏"}[i], m, nil), m == v.Mode))
	}
	out = append(out, conf("始终置顶", "alwaysOnTop", v.AlwaysOnTop), conf("显示调试信息", "debug", v.Debug))
	sep()
	if v.Source != "" {
		out = append(out, add("结束接收", "end", nil))
	}
	return append(out, add("停止接收服务", "stop", nil))
}
