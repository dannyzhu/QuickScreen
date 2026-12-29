package receiver

import (
	"crypto/rand"
	"fmt"
	"github.com/libp2p/zeroconf/v2"
	"github.com/skip2/go-qrcode"
	"html"
	"math/big"
	"net"
	"net/http"
	"path/filepath"
	"quickscreen/internal/direct"
	"quickscreen/internal/player"
	"slices"
	"strconv"
)

type listener struct {
	decoderStop, decoderDone chan struct{}
	playback
	rx           *direct.Receiver
	control, web int
	id, pin      string
	server       *http.Server
	ln           net.Listener
	mdns         *zeroconf.Server
	txt          []string
	iface        net.Interface
}

func Address() string {
	conn, e := net.Dial("udp4", "224.0.0.251:5353")
	if e != nil {
		return ""
	}
	defer conn.Close()
	ip := conn.LocalAddr().(*net.UDPAddr).IP
	if !ip.IsPrivate() {
		return ""
	}
	return ip.String()
}
func lanInterface(host string) (net.Interface, error) {
	all, _ := net.Interfaces()
	for _, i := range all {
		addrs, _ := i.Addrs()
		for _, a := range addrs {
			if v, ok := a.(*net.IPNet); ok && v.IP.Equal(net.ParseIP(host)) {
				return i, nil
			}
		}
	}
	return net.Interface{}, fmt.Errorf("没有可用的局域网地址")
}
func (c Settings) newPIN() string {
	if !c.DynamicPin {
		return c.Pin
	}
	n, _ := rand.Int(rand.Reader, big.NewInt(10000))
	return fmt.Sprintf("%04d", n)
}
func (s *Service) Start(host string, hwnd uintptr) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.intent.paused {
		return fmt.Errorf("锁屏或睡眠时无法启动接收")
	}
	if err := s.start(host, hwnd); err != nil {
		return err
	}
	s.intent = intent{want: true, host: host, hwnd: hwnd}
	return nil
}
func (s *Service) start(host string, hwnd uintptr) error {
	if s.state.Enabled {
		return nil
	}
	if s.invalid {
		return errInvalid
	}
	if host == "" {
		host = Address()
	}
	ip := net.ParseIP(host)
	if ip.To4() == nil || !(ip.IsPrivate() || ip.IsLoopback()) {
		return fmt.Errorf("需要连接可信的局域网")
	}
	iface, e := lanInterface(host)
	if e != nil {
		return e
	}
	c := s.cfg
	ports := [][2]int{{c.ControlPort, c.WebPort}}
	if c.ControlPort == 9870 && c.WebPort == 9980 {
		for i := 9970; i <= 9973; i++ {
			ports = append(ports, [2]int{i, i + 110})
		}
	}
	for _, pair := range ports {
		l := &listener{control: pair[0], web: pair[1], pin: c.newPIN(), iface: iface}
		l.ln, e = net.Listen("tcp4", fmt.Sprintf("%s:%d", host, l.web))
		if e != nil {
			continue
		}
		l.rx, e = direct.Start(direct.Config{IP: host, Directory: filepath.Join(s.dir, "identity"), PIN: l.pin, Codecs: "h265,h264", TCPPort: uint16(l.control), FirstLocked: c.Policy == "lock"})
		if e != nil {
			l.ln.Close()
			continue
		}
		l.id = "qs-" + l.rx.Fingerprint[:min(24, len(l.rx.Fingerprint))]
		if !ip.IsLoopback() || hwnd != 0 {
			l.output, e = player.Open(hwnd)
			if e != nil {
				l.ln.Close()
				l.rx.Close()
				return e
			}
			l.output.Volume(c.Volume, c.Muted)
			l.output.Aspect(c.Aspect)
			l.output.SubtitleStyle(c.SubtitleFont, c.SubtitleSize, c.SubtitleEffect, c.SubtitleBottomDp)
		}
		s.lan = l
		go s.readEvents(l)
		s.state.Enabled = true
		s.state.DirectReady = true
		s.state.Host = host
		s.state.DeviceID = l.id
		s.state.Code = direct.QuickCode(host, uint16(l.control))
		s.state.GuideURL = fmt.Sprintf("http://%s:%d/guide", host, l.web)
		s.state.Warning = ""
		l.server = server(http.HandlerFunc(s.publicRequest))
		go l.server.Serve(l.ln)
		s.updateLAN()
		return nil
	}
	return e
}
func (s *Service) Close() {
	s.admin.close()
	s.mu.Lock()
	defer s.mu.Unlock()
	s.intent.want = false
	s.stop()
}
func (s *Service) stop() {
	if l := s.lan; l != nil {
		s.lan = nil
		l.shutdown()
		if l.mdns != nil {
			l.mdns.Shutdown()
		}
		l.ln.Close()
		go l.server.Close()
		l.rx.Close()
	}
	s.state = State{Screens: s.state.Screens}
	s.remoteScreen = ""
	s.resolve()
}
func (v State) pixels() string {
	if m := v.Current; m != nil {
		return fmt.Sprintf("%dx%d@%d", m.Width, m.Height, m.Hz)
	}
	return ""
}
func (v State) maxRes() string {
	if m := v.Current; m != nil && m.Width > 0 && m.Height > 0 {
		w, h := fitPixels(m, 8192, 4320)
		fps := m.Hz
		if fps <= 0 || fps > 60 {
			fps = 60
		}
		return fmt.Sprintf("%dx%d@%d", max(w, h), min(w, h), fps)
	}
	return "1920x1080@60"
}
func (v State) codecCaps() string {
	// The user may select a larger display after the initial handshake.
	// Keep individual monitor identifiers out of discovery metadata.
	long, short := 1920, 1080
	for i := range v.Screens {
		m := &v.Screens[i]
		if !v.AllowDisplaySelection && (v.Current == nil || m.ID != v.Current.ID) {
			continue
		}
		if min(m.Width, m.Height) < 240 || max(m.Width, m.Height) > 32768 {
			continue
		}
		w, h := fitPixels(m, 8192, 4320)
		long, short = max(long, w, h), max(short, min(w, h))
	}
	return fmt.Sprintf("h265:%dx%d@60,h264:%dx%d@60", long, short, min(3840, long), min(2160, short))
}
func bit(b bool) string {
	if b {
		return "1"
	}
	return "0"
}
func (s *Service) updateLAN() {
	l := s.lan
	if l == nil {
		return
	}
	if s.state.Current == nil && s.state.Source != "" {
		s.end()
		return
	}
	s.syncProtocols()
	s.state.Busy = s.sending || s.state.Source != ""
	if s.sending || one(s.state.Source, "AirPlay", "DLNA") {
		l.rx.SetBusy("QuickScreen")
	} else {
		l.rx.SetBusy("")
	}
	v := s.snapshot()
	l.rx.SetDisplayState(v.DisplayState())
	diagnostics := v.Diagnostics && !v.Busy && v.Current != nil
	if diagnostics && l.output != nil {
		l.enableDecoder()
	}
	l.rx.SetDiagnostics(l.id, diagnostics)
	if !diagnostics {
		l.disableDecoder()
	}
	l.rx.SetPolicy(l.pin, v.Policy == "lock" || s.sending)
	if l.iface.Flags&net.FlagLoopback != 0 {
		return
	}
	txt := []string{"v=1", "platform=windows", "org=QuickScreen", "codecs=h265,h264", "id=" + l.id, "room=" + v.name(), "web_port=" + strconv.Itoa(l.web), "display_px=" + v.pixels(), "ver=" + s.version, "busy=" + bit(v.Busy), "pin=" + bit(v.RequiresPin), "preempt=" + v.Policy, "max_res=" + v.maxRes(), "codec_caps=" + v.codecCaps()}
	if slices.Equal(l.txt, txt) {
		return
	}
	if l.mdns != nil {
		l.mdns.Shutdown()
	}
	service, e := zeroconf.RegisterProxy(v.name(), "_quickscreen._tcp", "local", l.control, l.id, []string{v.Host}, txt, []net.Interface{l.iface})
	l.mdns = service
	if e != nil {
		s.state.Warning = "自动发现不可用，请用 IP 或快连码连接。"
		l.txt = nil
	} else {
		l.txt = txt
	}
}
func (s *Service) publicRequest(w http.ResponseWriter, r *http.Request) {
	headers(w)
	v := s.Status()
	if r.Method != "GET" || !v.Enabled {
		w.WriteHeader(404)
		return
	}
	switch r.URL.Path {
	case "/guide":
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		code := ""
		if v.ShowQuickCode {
			code = v.Code
		}
		fmt.Fprintf(w, `<!doctype html><meta charset=utf-8><meta name="viewport" content="width=device-width"><title>QuickScreen</title><style>body{padding:6vw;font:18px/1.6 system-ui;background:#112138;color:white}strong{font-size:2em;color:#95caff}</style><h1>%s</h1><p>电脑打开 QuickScreen，选择此设备或输入快连码。</p><strong>%s</strong><p>连接地址 %s:%d</p>`, html.EscapeString(v.name()), code, v.Host, v.ControlPort)
		if v.AirReady {
			fmt.Fprint(w, "<p>iPhone 打开控制中心，轻点「屏幕镜像」，选择上方设备。</p>")
		}
	case "/api/v1/bootstrap":
		state := "IDLE"
		if v.Source != "" {
			state = "CASTING"
		} else if v.Busy {
			state = "BUSY"
		}
		jsonReply(w, map[string]any{"device_id": v.DeviceID, "room_name": v.name(), "lan_ip": v.Host, "control_port": v.ControlPort, "web_port": v.WebPort, "app_version": s.version, "cast_state": state, "max_res": v.maxRes(), "codec_caps": v.codecCaps(), "supported_codecs": []string{"h264", "h265"}, "diagnostics_supported": true, "diagnostics_v1": v.Diagnostics && !v.Busy && v.Current != nil, "diagnostics_pin_required": v.RequiresPin, "platform": "windows", "display_px": v.pixels()})
	default:
		w.WriteHeader(404)
	}
}
func QR(url string) []byte {
	if url == "" {
		return nil
	}
	img, _ := qrcode.Encode(url, qrcode.Medium, 384)
	return img
}
