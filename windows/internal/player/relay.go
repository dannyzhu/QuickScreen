package player

import (
	"bufio"
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"path"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
)

var errSource = errors.New("无法播放此来源")

// FCUP serves video and language-specific audio under separate directories.
// Only playlist paths on the session's verified loopback helper are local.
var localPlaylist = regexp.MustCompile(`^/(?:[A-Za-z0-9_.-]+/)*[A-Za-z0-9_.-]+\.m3u8$`)
var resolution = regexp.MustCompile(`(?:^|,|:)RESOLUTION=[0-9]+x([0-9]+)`)
var audioGroup = regexp.MustCompile(`[:,]AUDIO="([^"]+)"`)
var mediaGroup = regexp.MustCompile(`[:,]GROUP-ID="([^"]+)"`)
var audioTrack = regexp.MustCompile(`[:,]TYPE=AUDIO(?:,|$)`)
var uriAttribute = regexp.MustCompile(`(?i)URI[ \t]*=`)
var uri = regexp.MustCompile(`([:,]URI=")([^"]+)(")`)
var suffix = regexp.MustCompile(`^\.[a-z0-9]{1,8}$`)

// Relay limits the player to per-session HTTP routes. It follows redirects itself,
// validates DNS answers at dial time, and never hands upstream URLs to the decoder.
type Relay struct {
	adaptive
	routeBytes int
	source     *url.URL
	local      bool
	prefix     string
	server     *http.Server
	client     *http.Client
	cancel     context.CancelFunc
	mu         sync.Mutex
	routes     map[string]*url.URL
	byURL      map[string]string
	heights    []int
	height     int
	slots      chan struct{}
}

func NewRelay(u *url.URL, local bool) (*Relay, error) {
	if !ValidSource(u, local) {
		return nil, errSource
	}
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		return nil, err
	}
	ctx, cancel := context.WithCancel(context.Background())
	var id [24]byte
	rand.Read(id[:])
	p := &Relay{source: u, local: local, cancel: cancel, prefix: "http://" + ln.Addr().String() + "/" + hex.EncodeToString(id[:]) + "/", routes: make(map[string]*url.URL), byURL: make(map[string]string), slots: make(chan struct{}, 12)}
	p.server = &http.Server{ReadHeaderTimeout: 4 * time.Second, IdleTimeout: 10 * time.Second, MaxHeaderBytes: 8192, BaseContext: func(net.Listener) context.Context { return ctx }, Handler: http.HandlerFunc(p.serve)}
	p.client = &http.Client{Transport: &http.Transport{DialContext: p.dial, MaxConnsPerHost: 8, IdleConnTimeout: 15 * time.Second, DisableCompression: true, TLSHandshakeTimeout: 8 * time.Second, ResponseHeaderTimeout: 10 * time.Second}, CheckRedirect: func(r *http.Request, via []*http.Request) error {
		if len(via) > 4 || !p.allowed(r.URL) || via[0].URL.Scheme == "https" && r.URL.Scheme != "https" {
			return errSource
		}
		return nil
	}}
	go p.server.Serve(ln)
	return p, nil
}
func (p *Relay) Close() { p.cancel(); p.server.Close(); p.client.CloseIdleConnections() }
func (p *Relay) Limit(h int) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.height = h
	p.explicit = true
	p.excluded = nil
}
func (p *Relay) selectedHeight() int {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.height
}
func (p *Relay) Qualities() []int { p.mu.Lock(); defer p.mu.Unlock(); return slices.Clone(p.heights) }
func (p *Relay) URL() string      { s, _ := p.route(p.source); return s }
func (p *Relay) allowed(u *url.URL) bool {
	if p.local && u.Scheme == "http" && u.Host == p.source.Host && u.User == nil {
		return localPlaylist.MatchString(u.EscapedPath()) && !strings.Contains(u.Path, "..") &&
			u.RawQuery == "" && !u.ForceQuery && u.Fragment == ""
	}
	if !ValidSource(u, false) {
		return false
	}
	if ip, err := netip.ParseAddr(u.Hostname()); err == nil && ip.IsPrivate() {
		return u.Scheme == p.source.Scheme && u.Host == p.source.Host
	}
	return true
}
func (p *Relay) dial(ctx context.Context, network, addr string) (net.Conn, error) {
	host, port, err := net.SplitHostPort(addr)
	if err != nil {
		return nil, errSource
	}
	d := net.Dialer{Timeout: 6 * time.Second}
	if p.local && addr == p.source.Host {
		return d.DialContext(ctx, "tcp4", "127.0.0.1:"+port)
	}
	ctx, cancel := context.WithTimeout(ctx, 9*time.Second)
	defer cancel()
	ips, err := net.DefaultResolver.LookupNetIP(ctx, "ip4", host)
	if err != nil {
		return nil, errSource
	}
	local, err := net.InterfaceAddrs()
	if err != nil {
		return nil, errSource
	}
outer:
	for _, ip := range ips {
		ip = ip.Unmap()
		if !ip.Is4() || !ip.IsGlobalUnicast() || ip.As4()[0] == 0 || ip.As4()[0] >= 224 || ip.IsPrivate() && addr != p.source.Host {
			continue
		}
		for _, a := range local {
			if prefix, e := netip.ParsePrefix(a.String()); e == nil && prefix.Addr().Unmap() == ip {
				continue outer
			}
		}
		if c, e := d.DialContext(ctx, "tcp4", net.JoinHostPort(ip.String(), port)); e == nil {
			return c, nil
		}
	}
	return nil, errSource
}
func (p *Relay) route(u *url.URL) (string, error) {
	if !p.allowed(u) || strings.Contains(u.EscapedPath(), "/../") {
		return "", errSource
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	if s := p.byURL[u.String()]; s != "" {
		return s, nil
	}
	if len(p.routes) >= 65536 || p.routeBytes+len(u.String()) > 32<<20 {
		return "", errSource
	}
	ext := strings.ToLower(path.Ext(u.Path))
	if !suffix.MatchString(ext) {
		ext = ".ts"
	}
	s := p.prefix + strconv.Itoa(len(p.routes)) + ext
	p.routeBytes += len(u.String())
	p.routes[s] = u
	p.byURL[u.String()] = s
	return s, nil
}

func (p *Relay) Playlist(base *url.URL, body string) (string, error) {
	if len(body) > 4<<20 || (!strings.HasPrefix(body, "#EXTM3U\n") && !strings.HasPrefix(body, "#EXTM3U\r\n")) || strings.ContainsRune(body, 0) {
		return "", errSource
	}
	lines := strings.Split(body, "\n")
	if p.local && base.Host == p.source.Host && base.Path != p.source.Path {
		p.recordTimeline(base, lines)
	}
	p.mu.Lock()
	limit := p.height
	p.mu.Unlock()
	var heights []int
	height := func(line string) int {
		if m := resolution.FindStringSubmatch(line); m != nil {
			v, _ := strconv.Atoi(m[1])
			return v
		}
		return 0
	}
	for _, line := range lines {
		if strings.HasPrefix(line, "#EXT-X-STREAM-INF:") {
			if h := height(line); h > 0 && !slices.Contains(heights, h) && len(heights) < 128 {
				heights = append(heights, h)
			}
		}
	}
	if len(heights) > 0 {
		slices.Sort(heights)
		if limit > 0 {
			limit = max(limit, heights[0])
		}
		slices.Reverse(heights)
		p.mu.Lock()
		p.heights = heights
		p.mu.Unlock()
	}
	link := func(s string) (string, error) {
		if len(s) > 16384 {
			return "", errSource
		}
		// Check before URL resolution cleans away dot segments.
		if p.local && (strings.Contains(s, "../") || strings.Contains(s, "/./") || strings.HasPrefix(s, "./")) {
			return "", errSource
		}
		u, err := base.Parse(s)
		if err != nil {
			return "", errSource
		}
		return p.route(u)
	}
	// libavformat probes each variant before mpv can choose one. For the
	// local AirPlay master, preserve every height in the menu but load just
	// one rendition. The helper orders compatible variants first on ties.
	selected, group := -1, ""
	if p.local && len(heights) > 0 {
		pick, e := p.choose(base, lines)
		if e != nil {
			return "", e
		}
		selected, group = pick.index, pick.group
	}
	var out strings.Builder
	skip := false
	for i, line := range lines {
		line = strings.TrimSpace(line)
		// UxPlay already expanded all YT fragment references. Do not relay its original URL template.
		if line == "" || strings.HasPrefix(line, "#YT-EXT-CONDENSED-URL:") {
			continue
		}
		if strings.HasPrefix(line, "#EXT-X-STREAM-INF:") && ((selected >= 0 && i != selected) || (selected < 0 && limit > 0 && height(line) > limit)) {
			skip = true
			continue
		}
		if selected >= 0 && strings.HasPrefix(line, "#EXT-X-MEDIA:") && audioTrack.MatchString(line) {
			if m := mediaGroup.FindStringSubmatch(line); m != nil && m[1] != group {
				continue
			}
		}
		if !strings.HasPrefix(line, "#") {
			if skip {
				skip = false
				continue
			}
			s, err := link(line)
			if err != nil {
				return "", err
			}
			line = s
		} else if uriAttribute.MatchString(line) {
			var failed bool
			line = uri.ReplaceAllStringFunc(line, func(attr string) string {
				parts := uri.FindStringSubmatch(attr)
				s, err := link(parts[2])
				failed = failed || err != nil
				return parts[1] + s + parts[3]
			})
			if failed || uriAttribute.MatchString(uri.ReplaceAllString(line, "")) {
				return "", errSource
			}
		}
		out.WriteString(line)
		out.WriteByte('\n')
	}
	return out.String(), nil
}
func (p *Relay) serve(w http.ResponseWriter, r *http.Request) {
	p.mu.Lock()
	u := p.routes["http://"+r.Host+r.RequestURI]
	p.mu.Unlock()
	if u == nil || (r.Method != "GET" && r.Method != "HEAD") {
		http.NotFound(w, r)
		return
	}
	select {
	case p.slots <- struct{}{}:
		defer func() { <-p.slots }()
	default:
		w.WriteHeader(503)
		return
	}
	req, err := http.NewRequestWithContext(r.Context(), r.Method, u.String(), nil)
	if err != nil {
		w.WriteHeader(400)
		return
	}
	if value := r.Header.Get("Range"); value != "" && !strings.Contains(value, ",") {
		req.Header.Set("Range", value)
	}
	begin := time.Now()
	resp, err := p.fetch(req)
	if err != nil {
		w.WriteHeader(502)
		return
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 && resp.StatusCode != 206 {
		w.WriteHeader(502)
		return
	}
	reader := bufio.NewReader(resp.Body)
	start, _ := reader.Peek(7)
	if r.Method == "GET" && (string(start) == "#EXTM3U" || strings.HasSuffix(resp.Request.URL.Path, ".m3u8")) {
		data, e := io.ReadAll(io.LimitReader(reader, (4<<20)+1))
		body, err := p.Playlist(resp.Request.URL, string(data))
		if e != nil || err != nil {
			w.WriteHeader(502)
			return
		}
		w.Header().Set("Content-Type", "application/vnd.apple.mpegurl")
		w.Header().Set("Content-Length", fmt.Sprint(len(body)))
		io.WriteString(w, body)
		return
	}
	if resp.ContentLength > 64<<30 {
		w.WriteHeader(413)
		return
	}
	for _, key := range []string{"Content-Length", "Content-Range", "Accept-Ranges"} {
		if val := resp.Header.Get(key); val != "" {
			w.Header().Set(key, val)
		}
	}
	w.Header().Set("Content-Type", "application/octet-stream")
	w.WriteHeader(resp.StatusCode)
	if r.Method == "GET" && len(start) > 0 {
		p.mu.Lock()
		if p.firstByte.IsZero() {
			p.firstByte = time.Now()
		}
		p.mu.Unlock()
	}
	n, e := io.Copy(w, io.LimitReader(reader, 64<<30))
	p.observeSegment(begin, n, e == nil && (resp.ContentLength < 0 || n == resp.ContentLength))
}
