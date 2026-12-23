package main

import (
	"github.com/egoist/mygo"
	"os"
	"path/filepath"
	"quickscreen/internal/update"
	"runtime"
	"time"
)

func (d *desktop) setupUpdates() {
	if runtime.GOOS != "windows" {
		return
	}
	u := &d.a.Updates
	u.Preferences = update.Load()
	u.Version = resolvedAppVersion()
	u.Status = "可手动检查正式版本"
	if dir, err := os.UserCacheDir(); err == nil {
		marker := filepath.Join(dir, "QuickScreen", "updates", "failed")
		if os.Remove(marker) == nil {
			u.Status = "上次安装取消或失败，请重试"
			u.Preferences.Next = time.Time{}
		}
	}
	u.Action = d.updateAction
	var tick func()
	tick = func() {
		mygo.RunOnMain(func() {
			if d.quitting {
				return
			}
			if u.Preferences.Due(time.Now(), d.a.UpdateBusy()) {
				d.updateAction("check")
			}
			time.AfterFunc(15*time.Minute, tick)
		})
	}
	time.AfterFunc(15*time.Second, tick)
}

func (d *desktop) updateAction(action string) {
	u := &d.a.Updates
	switch action {
	case "licenses":
		exe, err := os.Executable()
		if err != nil || mygo.Shell.OpenPath(filepath.Join(filepath.Dir(exe), "OpenSource.txt")) != nil {
			u.Status = "无法打开许可文件，请查看安装目录中的 OpenSource.txt"
		}
		return
	case "source":
		_ = mygo.Shell.OpenExternal("https://github.com/dannyzhu/QuickScreen/releases")
		return
	}
	if action == "settings" {
		u.Preferences.Next = time.Time{}
		if err := u.Preferences.Save(); err != nil {
			u.Status = "无法保存更新设置"
		}
		if u.Preferences.Check && !d.a.UpdateBusy() {
			d.updateAction("check")
		}
		return
	}
	if u.Working || d.quitting {
		return
	}
	switch action {
	case "check":
		u.Status = "正在检查更新…"
		u.Working = true
		current := u.Version
		go func() {
			next, err := update.Check(current)
			mygo.RunOnMain(func() {
				if d.quitting {
					return
				}
				u.Working = false
				u.Path = ""
				u.Available = next
				u.Preferences.Pending = next != nil
				u.Preferences.Next = time.Now().Add(24 * time.Hour)
				switch {
				case err != nil:
					u.Status = "无法获取或验证更新，请稍后重试"
					u.Preferences.Next = time.Now().Add(time.Hour)
				case next == nil:
					u.Status = "已是最新版本"
				default:
					u.Status = "发现新版本 v" + next.Version
					if u.Preferences.Check && u.Preferences.Auto && !d.a.UpdateBusy() {
						d.updateAction("download")
					}
				}
				_ = u.Preferences.Save()
				d.invalidate()
			})
		}()
	case "download":
		if u.Available == nil || d.a.UpdateBusy() {
			return
		}
		u.Working = true
		u.Status = "正在下载并验证更新…"
		item := *u.Available
		go func() {
			path, err := item.Download()
			mygo.RunOnMain(func() {
				if d.quitting {
					return
				}
				u.Working = false
				if err != nil {
					u.Status = "下载或校验失败，请重试"
					u.Preferences.Next = time.Now().Add(time.Hour)
					_ = u.Preferences.Save()
				} else {
					u.Path = path
					u.Status = "v" + item.Version + " 已就绪"
				}
				d.invalidate()
			})
		}()
	case "install":
		if u.Available != nil && u.Path != "" && !d.a.UpdateBusy() {
			u.Manual = true
			d.Quit()
		}
	}
	d.invalidate()
}

func (d *desktop) applyUpdates() {
	u := &d.a.Updates
	if u.Available != nil && u.Path != "" && (u.Manual || (u.Preferences.Check && u.Preferences.Auto)) {
		if err := u.Available.Apply(u.Path, u.Manual); err != nil {
			_ = os.WriteFile(filepath.Join(filepath.Dir(u.Path), "failed"), []byte("failed"), 0600)
		}
	}
}
