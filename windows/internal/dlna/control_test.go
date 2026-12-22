package dlna_test

import (
	"io"
	"net"
	"net/http"
	"quickscreen/internal/dlna"
	"strings"
	"sync/atomic"
	"testing"
)

func post(t *testing.T, base, name, action, args string, ok bool) string {
	t.Helper()
	urn := "urn:schemas-upnp-org:service:" + name + ":1"
	payload := `<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body><u:` + action + ` xmlns:u="` + urn + `"><InstanceID>0</InstanceID>` + args + "</u:" + action + "></s:Body></s:Envelope>"
	req, e := http.NewRequest("POST", base+"/control/"+strings.ToLower(name), strings.NewReader(payload))
	if e != nil {
		t.Fatal(e)
	}
	req.Header.Set("SOAPAction", `"`+urn+"#"+action+`"`)
	res, e := client.Do(req)
	if e != nil {
		t.Fatal(e)
	}
	defer res.Body.Close()
	body, _ := io.ReadAll(res.Body)
	if (ok && res.StatusCode != 200) || (!ok && res.StatusCode != 500) {
		t.Fatalf("%s %d %s", action, res.StatusCode, body)
	}
	return string(body)
}
func TestPlayAndControls(t *testing.T) {
	events := make(chan dlna.Command, 10)
	_, base := start(t, func(c dlna.Command) (dlna.State, error) {
		if c.Action != "status" {
			events <- c
		}
		return dlna.State{Playing: true, Duration: 95, Position: 23, Volume: 35}, nil
	})
	const avt = "AVTransport"
	post(t, base, avt, "Pause", "", false)
	for _, url := range []string{"file:///test.mov", "http://192.168.1.2/file", "http://user@host.example/path", "http://localhost:9000/play", "http://169.254.169.254/x", "http://127.1/x"} {
		post(t, base, avt, "SetAVTransportURI", "<CurrentURI>"+url+"</CurrentURI>", false)
	}
	post(t, base, avt, "SetAVTransportURI", "<CurrentURI>https://example.invalid/movie.mp4</CurrentURI>", true)
	if c := <-events; c.URL != "https://example.invalid/movie.mp4" || c.Peer != "127.0.0.1" || c.Action != "play" {
		t.Fatal(c)
	}
	if !strings.Contains(post(t, base, avt, "GetPositionInfo", "", true), "<RelTime>00:00:23</RelTime>") {
		t.Fatal("position missing")
	}
	post(t, base, avt, "Seek", "<Unit>REL_TIME</Unit><Target>00:81:00</Target>", false)
	for _, v := range []struct {
		s, a, args, want string
		value            float64
	}{
		{avt, "Seek", "<Unit>REL_TIME</Unit><Target>00:01:12.5</Target>", "seek", 72.5},
		{avt, "Pause", "", "pause", 0}, {avt, "Play", "<Speed>3/2</Speed>", "resume", 1.5},
		{"RenderingControl", "SetVolume", "<DesiredVolume>32</DesiredVolume>", "volume", 32},
		{"RenderingControl", "SetMute", "<DesiredMute>1</DesiredMute>", "mute", 1},
		{avt, "Stop", "", "stop", 0},
	} {
		post(t, base, v.s, v.a, v.args, true)
		select {
		case c := <-events:
			if c.Action != v.want || c.Value != v.value || c.URL != "" {
				t.Fatal(c)
			}
		default:
			t.Fatal("no command", v.a)
		}
	}
	post(t, base, avt, "Play", "", false)
}

func TestLockedPlaybackDoesNotTransferToASecondController(t *testing.T) {
	// Use a second local address only as the source of a connection to loopback.
	addrs, _ := net.InterfaceAddrs()
	var ip net.IP
	for _, a := range addrs {
		if n, ok := a.(*net.IPNet); ok && n.IP.To4() != nil && n.IP.IsPrivate() {
			ip = n.IP
			break
		}
	}
	if ip == nil {
		t.Skip("no second local address")
	}
	var allow atomic.Bool
	_, base := start(t, func(c dlna.Command) (dlna.State, error) {
		return dlna.State{Playing: true, AllowTakeover: allow.Load()}, nil
	})
	const action = "SetAVTransportURI"
	const arg = "<CurrentURI>https://example.invalid/demo.mp4</CurrentURI>"
	post(t, base, "AVTransport", action, arg, true)
	old := client.Transport
	defer func() { client.Transport = old }()
	tr := &http.Transport{DialContext: (&net.Dialer{LocalAddr: &net.TCPAddr{IP: ip}}).DialContext}
	defer tr.CloseIdleConnections()
	client.Transport = tr
	post(t, base, "AVTransport", action, arg, false)
	allow.Store(true)
	post(t, base, "AVTransport", action, arg, true)
	client.Transport = old
	post(t, base, "AVTransport", "Pause", "", false)
}
