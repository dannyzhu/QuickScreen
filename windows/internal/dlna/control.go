package dlna

import (
	"bytes"
	"encoding/xml"
	"fmt"
	"html"
	"io"
	"math"
	"net/http"
	"net/netip"
	"net/url"
	"regexp"
	"slices"
	"strconv"
	"strings"
)

const protocols = "http-get:*:video/mp4:*,http-get:*:video/quicktime:*,http-get:*:application/vnd.apple.mpegurl:*,http-get:*:application/x-mpegURL:*,http-get:*:audio/mp4:*,http-get:*:audio/mpeg:*,http-get:*:audio/aac:*"

var publicName = regexp.MustCompile(`^[a-z0-9.-]+\.[a-z][a-z0-9-]*$`)

func allowedSource(source, peer string) bool {
	if len(source) > 8192 || strings.Contains(source, "\\") {
		return false
	}
	u, e := url.Parse(source)
	if e != nil || u.User != nil || u.Scheme != "http" && u.Scheme != "https" {
		return false
	}
	if p := u.Port(); p != "" {
		v, e := strconv.ParseUint(p, 10, 16)
		if e != nil || v == 0 {
			return false
		}
	}
	host := strings.ToLower(u.Hostname())
	if ip, e := netip.ParseAddr(host); e == nil {
		return ip.Is4() && ip.IsGlobalUnicast() && ip.As4()[0] != 0 && ip.As4()[0] < 224 && (!ip.IsPrivate() || host == peer)
	}
	return publicName.MatchString(host) && !strings.HasSuffix(host, ".local") && !strings.HasSuffix(host, ".internal") && !strings.HasSuffix(host, ".localhost")
}

type arg struct {
	XMLName xml.Name
	Value   string `xml:",chardata"`
}
type requestAction struct {
	XMLName xml.Name
	Args    []arg `xml:",any"`
}
type envelope struct {
	XMLName xml.Name `xml:"Envelope"`
	Body    []struct {
		Actions []requestAction `xml:",any"`
	} `xml:"Body"`
}

func decode(req *http.Request, s service) (string, map[string]string) {
	body, err := io.ReadAll(io.LimitReader(req.Body, 262145))
	var doc envelope
	if err != nil || len(body) > 262144 || bytes.Contains(body, []byte("<!DOCTYPE")) || bytes.Contains(body, []byte("<!ENTITY")) || xml.Unmarshal(body, &doc) != nil || len(doc.Body) != 1 || len(doc.Body[0].Actions) != 1 {
		return "", nil
	}
	a := doc.Body[0].Actions[0]
	name := a.XMLName.Local
	if a.XMLName.Space != s.urn() || !slices.ContainsFunc(s.actions, func(x action) bool { return x.name == name }) {
		return "", nil
	}
	if h := req.Header.Values("SOAPACTION"); len(h) > 1 || len(h) == 1 && strings.Trim(h[0], "\"") != s.urn()+"#"+name {
		return "", nil
	}
	vals := map[string]string{}
	for _, v := range a.Args {
		if _, dup := vals[v.XMLName.Local]; dup {
			return "", nil
		}
		vals[v.XMLName.Local] = strings.TrimSpace(v.Value)
	}
	return name, vals
}
func soap(w http.ResponseWriter, code int, payload string) {
	w.Header().Set("EXT", "")
	w.WriteHeader(code)
	io.WriteString(w, xmlDecl+`<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body>`+payload+"</s:Body></s:Envelope>")
}
func fault(w http.ResponseWriter, code int, message string) {
	soap(w, 500, fmt.Sprintf(`<s:Fault><faultcode>s:Client</faultcode><faultstring>UPnPError</faultstring><detail><UPnPError xmlns="urn:schemas-upnp-org:control-1-0"><errorCode>%d</errorCode><errorDescription>%s</errorDescription></UPnPError></detail></s:Fault>`, code, message))
}
func formatTime(v float64) string {
	n := int(max(0, min(v, 359999999)))
	return fmt.Sprintf("%02d:%02d:%02d", n/3600, n/60%60, n%60)
}
func seek(v string) (float64, bool) {
	fields := strings.Split(v, ":")
	if len(fields) != 3 {
		return 0, false
	}
	h, e1 := strconv.ParseUint(fields[0], 10, 32)
	m, e2 := strconv.ParseUint(fields[1], 10, 8)
	s, e3 := strconv.ParseFloat(fields[2], 64)
	return float64(h*3600+m*60) + s, e1 == nil && e2 == nil && e3 == nil && h <= 99999 && m < 60 && s >= 0 && s < 60
}
func (r *Renderer) active(peer string, state State) bool {
	p := r.owner.Load()
	return p != nil && *p == peer && (state.Playing || state.Paused)
}
func transport(active bool, state State) string {
	if !active {
		return "STOPPED"
	}
	if state.Paused {
		return "PAUSED_PLAYBACK"
	}
	return "PLAYING"
}
func boolStr(v bool) string {
	if v {
		return "1"
	}
	return "0"
}
func (r *Renderer) control(w http.ResponseWriter, req *http.Request, peer string, s service) {
	a, v := decode(req, s)
	if a == "" {
		fault(w, 401, "Invalid Action")
		return
	}
	if id := v["InstanceID"]; id != "" && id != "0" {
		fault(w, 718, "Invalid InstanceID")
		return
	}
	ok := func(args ...string) {
		var body strings.Builder
		for i := 0; i < len(args); i += 2 {
			fmt.Fprintf(&body, "<%s>%s</%s>", args[i], html.EscapeString(args[i+1]), args[i])
		}
		soap(w, 200, `<u:`+a+`Response xmlns:u="`+s.urn()+`">`+body.String()+"</u:"+a+"Response>")
	}
	denied := func() { fault(w, 701, "Transition not available") }
	if !strings.HasPrefix(a, "Get") {
		if !r.mutating.CompareAndSwap(false, true) {
			denied()
			return
		}
		defer r.mutating.Store(false)
	}
	if r.ctx.Err() != nil {
		denied()
		return
	}
	state, err := r.handler(Command{Action: "status", Peer: peer})
	if err != nil || r.ctx.Err() != nil {
		denied()
		return
	}
	current := r.active(peer, state)
	if !current {
		state.Position = 0
		state.Duration = 0
	}
	dur := formatTime(state.Duration)
	cmd := Command{Peer: peer}
	switch a {
	case "GetProtocolInfo":
		ok("Source", "", "Sink", protocols)
	case "GetCurrentConnectionIDs":
		id := ""
		if current {
			id = "0"
		}
		ok("ConnectionIDs", id)
	case "GetCurrentConnectionInfo":
		ok("RcsID", "0", "AVTransportID", "0", "ProtocolInfo", "http-get:*:*:*", "PeerConnectionManager", "", "PeerConnectionID", "-1", "Direction", "Input", "Status", "OK")
	case "GetTransportInfo":
		ok("CurrentTransportState", transport(current, state), "CurrentTransportStatus", "OK", "CurrentSpeed", "1")
	case "GetPositionInfo":
		pos := formatTime(state.Position)
		ok("Track", boolStr(current), "TrackDuration", dur, "TrackMetaData", "", "TrackURI", "", "RelTime", pos, "AbsTime", pos, "RelCount", "0", "AbsCount", "0")
	case "GetMediaInfo":
		ok("NrTracks", boolStr(current), "MediaDuration", dur, "CurrentURI", "", "CurrentURIMetaData", "", "NextURI", "", "NextURIMetaData", "", "PlayMedium", "NETWORK", "RecordMedium", "NOT_IMPLEMENTED", "WriteStatus", "NOT_IMPLEMENTED")
	case "GetTransportSettings":
		ok("PlayMode", "NORMAL", "RecQualityMode", "NOT_IMPLEMENTED")
	case "GetDeviceCapabilities":
		ok("PlayMedia", "NETWORK", "RecMedia", "NOT_IMPLEMENTED", "RecQualityModes", "NOT_IMPLEMENTED")
	case "GetCurrentTransportActions":
		actions := ""
		if current {
			actions = "Play,Pause,Stop,Seek"
		}
		ok("Actions", actions)
	case "GetVolume":
		ok("CurrentVolume", strconv.Itoa(state.Volume))
	case "GetMute":
		ok("CurrentMute", boolStr(state.Muted))
	case "SetAVTransportURI":
		if !current && r.owner.Load() != nil && (state.Playing || state.Paused) && !state.AllowTakeover {
			denied()
			return
		}
		raw := v["CurrentURI"]
		if raw == "" || raw == "null" {
			if !current {
				if state.Playing || state.Paused {
					denied()
				} else {
					ok()
				}
				return
			}
			cmd.Action = "stop"
		} else {
			if !allowedSource(raw, peer) {
				fault(w, 714, "Illegal MIME-type")
				return
			}
			cmd.Action = "play"
			cmd.URL = raw
		}
	default:
		if !current {
			denied()
			return
		}
		switch a {
		case "Play":
			rate, ok := map[string]float64{"": 1, "1/1": 1, "5/4": 1.25, "3/2": 1.5, "7/4": 1.75, "2/1": 2}[v["Speed"]]
			if !ok {
				rate, _ = strconv.ParseFloat(v["Speed"], 64)
			}
			if !slices.Contains([]float64{1, 1.25, 1.5, 1.75, 2}, rate) {
				fault(w, 717, "Play speed not supported")
				return
			}
			cmd.Action = "resume"
			cmd.Value = rate
		case "Pause":
			cmd.Action = "pause"
		case "Stop":
			cmd.Action = "stop"
		case "Seek":
			if unit := v["Unit"]; unit != "ABS_TIME" && unit != "REL_TIME" {
				fault(w, 710, "Seek mode not supported")
				return
			}
			target, valid := seek(v["Target"])
			if !valid || !(state.Duration > 0) {
				fault(w, 711, "Illegal seek target")
				return
			}
			cmd.Action = "seek"
			cmd.Value = math.Min(target, state.Duration)
		case "SetVolume":
			level, err := strconv.Atoi(v["DesiredVolume"])
			if err != nil || level < 0 || level > 100 {
				fault(w, 402, "Invalid Args")
				return
			}
			cmd.Action = "volume"
			cmd.Value = float64(level)
		case "SetMute":
			cmd.Action = "mute"
			switch strings.ToLower(v["DesiredMute"]) {
			case "1", "true", "yes":
				cmd.Value = 1
			case "0", "false", "no":
			default:
				fault(w, 402, "Invalid Args")
				return
			}
		default:
			fault(w, 401, "Invalid Action")
			return
		}
	}
	if cmd.Action != "" {
		if r.ctx.Err() != nil {
			denied()
			return
		}
		if _, err = r.handler(cmd); err != nil {
			denied()
			return
		}
		switch cmd.Action {
		case "play":
			r.owner.Store(&peer)
		case "stop":
			r.owner.Store(nil)
		}
		ok()
	}
}
