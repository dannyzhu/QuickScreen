package receiver

import (
	"bytes"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"quickscreen/internal/player"
	"regexp"
	"strings"
	"sync"
	"time"
	"unicode"
	"unicode/utf8"
)

type Settings struct {
	AirPlayResolution     string `json:"airPlayResolution"`
	AirPlayFPS            string `json:"airPlayFPS"`
	LoadingScalePct       int    `json:"loadingScalePct"`
	SubtitleBottomDp      int    `json:"subtitleBottomDp"`
	SubtitleSize          int    `json:"subtitleSize"`
	SubtitleEffect        string `json:"subtitleEffect"`
	SubtitleFont          string `json:"subtitleFont"`
	DisplayMode           string `json:"displayMode"`
	Pin                   string `json:"pin,omitempty"`
	Name                  string `json:"name"`
	Presentation          string `json:"presentation"`
	Diagnostics           bool   `json:"diagnostics"`
	AirPlay               bool   `json:"airPlay"`
	DLNA                  bool   `json:"dlna"`
	DynamicPin            bool   `json:"dynamicPin"`
	Debug                 bool   `json:"debug"`
	AlwaysOnTop           bool   `json:"alwaysOnTop"`
	OutputScreen          string `json:"outputScreen"`
	AllowDisplaySelection bool   `json:"allowDisplaySelection"`
	Muted                 bool   `json:"muted"`
	Volume                int    `json:"volume"`
	Wallpaper4K           bool   `json:"wallpaper4K"`
	WallpaperHDR          bool   `json:"wallpaperHDR"`
	WallpaperMotion       string `json:"wallpaperMotion"`
	StandbyClock          bool   `json:"standbyClock"`
	StandbyDate           bool   `json:"standbyDate"`
	StandbyGuide          bool   `json:"standbyGuide"`
	WallpaperInterval     int    `json:"wallpaperInterval"`
	LogoVisible           bool   `json:"logoVisible"`
	LogoHeightDp          int    `json:"logoHeightDp"`
	CompanyName           string `json:"companyName"`
	TitleFontSizeSp       int    `json:"titleFontSizeSp"`
	RoomFontSizeSp        int    `json:"roomFontSizeSp"`
	CustomBroadcastName   string `json:"customBroadcastName"`
	CardTheme             string `json:"cardTheme"`
	InfoAlign             string `json:"infoAlign"`
	Clock24h              bool   `json:"clock24h"`
	TimeFontSizeSp        int    `json:"timeFontSizeSp"`
	DateFontSizeSp        int    `json:"dateFontSizeSp"`
	ShowWifiHint          bool   `json:"showWifiHint"`
	WifiSsid              string `json:"wifiSsid"`
	WifiPassword          string `json:"wifiPassword"`
	ShowQuickCode         bool   `json:"showQuickCode"`
	WelcomeNotice         string `json:"welcomeNotice"`
	PanelWidthPct         int    `json:"panelWidthPct"`
	PanelMarginTopDp      int    `json:"panelMarginTopDp"`
	PanelMarginBottomDp   int    `json:"panelMarginBottomDp"`
	PanelMarginLeftDp     int    `json:"panelMarginLeftDp"`
	PanelMarginRightDp    int    `json:"panelMarginRightDp"`
	PanelBgOpacityPct     int    `json:"panelBgOpacityPct"`
	QRSizeDp              int    `json:"qrSizeDp"`
	QRShowText            bool   `json:"qrShowText"`
	HideStandbyQr         bool   `json:"hideStandbyQr"`
	FitMode               string `json:"fitMode"`
	OledPixelShift        bool   `json:"oledPixelShift"`
	KeepScreenOn          bool   `json:"keepScreenOn"`
	ControlPort           int    `json:"controlPort"`
	WebPort               int    `json:"webPort"`
	Aspect                string `json:"aspect"`
	Template              string `json:"template"`
	Policy                string `json:"policy"`
}

func defaults() Settings {
	return Settings{LoadingScalePct: 50, SubtitleBottomDp: 3, SubtitleSize: 100, SubtitleFont: "auto", SubtitleEffect: "default", DisplayMode: "window",
		Name:                  "QuickScreen Windows",
		Presentation:          "silent",
		Diagnostics:           false,
		AirPlay:               true,
		AirPlayResolution:     "auto",
		AirPlayFPS:            "auto",
		DLNA:                  true,
		DynamicPin:            false,
		Debug:                 false,
		AlwaysOnTop:           false,
		OutputScreen:          "auto",
		AllowDisplaySelection: false,
		Muted:                 false,
		Volume:                100,
		Wallpaper4K:           true,
		WallpaperHDR:          true,
		WallpaperMotion:       "both",
		StandbyClock:          true,
		StandbyDate:           true,
		StandbyGuide:          true,
		WallpaperInterval:     15,
		LogoVisible:           true,
		LogoHeightDp:          56,
		CompanyName:           "QuickScreen",
		TitleFontSizeSp:       32,
		RoomFontSizeSp:        22,
		CustomBroadcastName:   "",
		CardTheme:             "dark",
		InfoAlign:             "left",
		Clock24h:              true,
		TimeFontSizeSp:        54,
		DateFontSizeSp:        16,
		ShowWifiHint:          true,
		WifiSsid:              "",
		WifiPassword:          "",
		ShowQuickCode:         true,
		WelcomeNotice:         "支持 iPhone 屏幕镜像或使用 QuickScreen 桌面端无线扩展副屏",
		PanelWidthPct:         38,
		PanelMarginTopDp:      32,
		PanelMarginBottomDp:   32,
		PanelMarginLeftDp:     24,
		PanelMarginRightDp:    32,
		PanelBgOpacityPct:     78,
		QRSizeDp:              30,
		QRShowText:            true,
		HideStandbyQr:         false,
		FitMode:               "cover",
		OledPixelShift:        false,
		KeepScreenOn:          true,
		ControlPort:           9870,
		WebPort:               9980,
		Aspect:                "fit",
		Template:              "minimal",
		Policy:                "last"}
}

type State struct {
	PlaybackID                       uint64 `json:"-"`
	AirHandoff                       bool   `json:"-"`
	HasRemote, OnDemand              bool
	RemoteQR, Version, HUD           string
	Video                            bool
	Media                            player.Status
	DeviceID, GuideURL, TemporaryPIN string
	Current                          *Screen
	Screens                          []Screen
	Mode                             string
	Preview                          bool
	Focus                            uint64

	Settings
	Enabled, Busy, DirectReady, AirReady, DLNAReady, RequiresPin, HasWifiPassword bool
	LogoID                                                                        string
	Wallpapers                                                                    []string
	Host, Code, Warning, Source                                                   string
}
type Service struct {
	intent                   intent
	lan                      *listener
	invalid, sending         bool
	mu                       sync.Mutex
	dir, version             string
	cfg                      Settings
	state                    State
	admin                    localAdmin
	autoScreen, remoteScreen string
	media                    gallery
}

func New(dir, version string) *Service {
	s := &Service{dir: dir, version: version, cfg: defaults()}
	data, e := os.ReadFile(filepath.Join(dir, "settings.json"))
	if e == nil {
		e = json.Unmarshal(data, &s.cfg)
		if e == nil {
			e = s.cfg.validate()
		}
	}
	if e != nil && !os.IsNotExist(e) {
		s.cfg = defaults()
		s.invalid = true
		s.state.Warning = "接收配置无效，请重新保存设置后开启接收。"
	}
	s.loadMedia()
	return s
}

func (s *Service) Status() State { s.mu.Lock(); defer s.mu.Unlock(); return s.snapshot() }
func (s *Service) snapshot() State {
	v := s.state
	v.Screens = append([]Screen(nil), s.state.Screens...)
	if v.Current != nil {
		d := *v.Current
		v.Current = &d
	}
	if v.Mode == "" {
		v.Mode = s.cfg.DisplayMode
	}

	v.Settings = s.cfg
	v.Version = s.version
	if s.lan != nil {
		v.AirHandoff = v.Mode != "window" && v.Presentation == "silent" && v.AirPlay &&
			v.Source == "" && time.Now().Before(s.lan.airHandoffUntil)
		if v.Warning == "" {
			v.Warning = s.lan.airHealth.message
		}
		v.ControlPort = s.lan.control
		v.WebPort = s.lan.web
		if s.cfg.DynamicPin {
			v.TemporaryPIN = s.lan.pin
		}
	}
	v.LogoID = s.media.Logo
	v.Wallpapers = append([]string{}, s.media.Wallpapers...)
	v.RequiresPin = v.Pin != "" || v.DynamicPin
	v.HasWifiPassword = v.WifiPassword != ""
	v.Pin = ""
	v.WifiPassword = ""
	return v
}
func (s *Service) Configure(patch map[string]any) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	next := s.cfg
	if _, exists := patch["pin"]; exists {
		next.Pin = ""
	}
	for k, v := range patch {
		if v == nil && k != "pin" {
			return errInvalid
		}
	}
	raw, e := json.Marshal(patch)
	if e != nil {
		return e
	}
	decoder := json.NewDecoder(bytes.NewReader(raw))
	decoder.DisallowUnknownFields()
	if decoder.Decode(&next) != nil {
		return errInvalid
	}
	// The shared desktop settings page encodes silent fullscreen this way.
	if next.Presentation == "fullscreen" && next.DisplayMode == "fullscreen" {
		next.Presentation = "silent"
	}
	if next.validate() != nil {
		return errInvalid
	}
	data, e := json.Marshal(next)
	if e != nil {
		return e
	}
	if e = writeAtomic(filepath.Join(s.dir, "settings.json"), data); e != nil {
		return e
	}
	// A standby-only web edit repeats the saved default. Only an explicit
	// mode selection should supersede a choice from the playback menu.
	_, standbyEdit := patch["presentation"]
	if _, ok := patch["displayMode"]; ok && (!standbyEdit || next.DisplayMode != s.cfg.DisplayMode) {
		s.state.Mode = ""
	}
	if _, ok := patch["presentation"]; ok {
		s.state.Preview = false
	}
	if next.OutputScreen != s.cfg.OutputScreen || !next.AllowDisplaySelection {
		s.remoteScreen = ""
	}
	if l := s.lan; l != nil {
		authChanged := s.cfg.Pin != next.Pin || s.cfg.DynamicPin != next.DynamicPin
		renamed := s.cfg.name() != next.name()
		if s.state.Source != "" && (authChanged || renamed ||
			s.state.Source == "AirPlay" && !next.AirPlay || s.state.Source == "DLNA" && !next.DLNA) {
			s.finishSession()
		}
		if authChanged {
			l.pin = next.newPIN()
		}
		if renamed {
			if l.air != nil {
				l.air.Stop()
				l.air = nil
			}
			if l.renderer != nil {
				l.renderer.Stop()
				l.renderer = nil
			}
		}
		if l.output != nil {
			l.output.Volume(next.Volume, next.Muted)
			l.output.Aspect(next.Aspect)
			l.output.SubtitleStyle(next.SubtitleFont, next.SubtitleSize, next.SubtitleEffect, next.SubtitleBottomDp)
		}
	}
	s.invalid = false
	s.cfg = next
	s.resolve()
	s.state.Warning = ""
	s.updateLAN()
	return nil
}
func writeAtomic(path string, data []byte) error {
	dir := filepath.Dir(path)
	if e := os.MkdirAll(dir, 0700); e != nil {
		return e
	}
	f, e := os.CreateTemp(dir, ".new-")
	if e != nil {
		return e
	}
	defer os.Remove(f.Name())
	_, e = f.Write(data)
	if e == nil {
		e = f.Sync()
	}
	closeErr := f.Close()
	if e != nil {
		return e
	}
	if closeErr != nil {
		return closeErr
	}
	return os.Rename(f.Name(), path)
}

var errInvalid = errors.New("接收设置无效")

func one(a string, options ...string) bool {
	for _, v := range options {
		if a == v {
			return true
		}
	}
	return false
}
func validName(n string) bool { return len(n) <= 48 && strings.IndexFunc(n, unicode.IsControl) < 0 }
func (c Settings) name() string {
	if n := strings.TrimSpace(c.CustomBroadcastName); n != "" {
		return n
	}
	return strings.TrimSpace(c.Name)
}
func (c Settings) validate() error {
	if !one(c.AirPlayResolution, "auto", "1080p", "2k", "4k", "5k") || !one(c.AirPlayFPS, "auto", "30", "60") {
		return errInvalid
	}
	if !one(c.SubtitleFont, "auto", "sans", "serif", "mono") || !one(c.SubtitleEffect, "default", "outline", "none", "shadow", "background") || c.SubtitleSize < 50 || c.SubtitleSize > 200 || c.SubtitleBottomDp < 0 || c.SubtitleBottomDp > 100 {
		return errInvalid
	}
	if strings.TrimSpace(c.Name) == "" || !validName(c.Name) || !validName(c.CustomBroadcastName) || !one(c.DisplayMode, "window", "pip", "fullscreen") || !one(c.Presentation, "silent", "standby") || !one(c.Template, "classic", "meeting", "minimal") || !one(c.WallpaperMotion, "none", "pan", "breathe", "both") || !one(c.CardTheme, "auto", "light", "dark") || !one(c.InfoAlign, "center", "left") || !one(c.Aspect, "fit", "fill", "stretch") || !one(c.FitMode, "cover", "contain") || !one(c.Policy, "last", "lock") || c.ControlPort == c.WebPort {
		return errInvalid
	}
	if ok, _ := regexp.MatchString("^(auto|primary|[a-fA-F0-9]{32})$", c.OutputScreen); !ok {
		return errInvalid
	}
	if ok, _ := regexp.MatchString("^([0-9]{4})?$", c.Pin); !ok {
		return errInvalid
	}
	for _, r := range [][3]int{{c.LoadingScalePct, 40, 120}, {c.Volume, 0, 100}, {c.WallpaperInterval, 0, 3600}, {c.ControlPort, 1024, 65535}, {c.WebPort, 1024, 65535}, {c.LogoHeightDp, 24, 160}, {c.TitleFontSizeSp, 18, 64}, {c.RoomFontSizeSp, 16, 48}, {c.TimeFontSizeSp, 32, 96}, {c.DateFontSizeSp, 12, 32}, {c.PanelWidthPct, 24, 58}, {c.PanelMarginTopDp, 0, 96}, {c.PanelMarginBottomDp, 0, 96}, {c.PanelMarginLeftDp, 0, 96}, {c.PanelMarginRightDp, 0, 96}, {c.PanelBgOpacityPct, 0, 100}, {c.QRSizeDp, 24, 180}, {utf8.RuneCountInString(c.CompanyName), 0, 120}, {utf8.RuneCountInString(c.WelcomeNotice), 0, 240}, {utf8.RuneCountInString(c.WifiSsid), 0, 64}, {utf8.RuneCountInString(c.WifiPassword), 0, 64}} {
		if r[0] < r[1] || r[0] > r[2] {
			return errInvalid
		}
	}
	if c.WallpaperInterval > 0 && c.WallpaperInterval < 5 {
		return errInvalid
	}
	return nil
}
