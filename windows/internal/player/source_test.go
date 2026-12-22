package player

import (
	"net/url"
	"strings"
	"testing"
)

func TestSourcePolicy(t *testing.T) {
	for _, tt := range []struct {
		raw       string
		local, ok bool
	}{
		{"http://192.168.4.5:9090/a.mp4", false, true},
		{"https://cdn.example.org/live.m3u8", false, true},
		{"file:///x", false, false}, {"http://username@cnn.com/", false, false}, {"http://127.0.0.1/a", false, false},
		{"http://127.1/a", false, false}, {"http://[::1]/a", false, false}, {"http://169.254.169.254/", false, false},
		{"http://localhost:9191/master.m3u8", false, false}, {"http://localhost:9191/master.m3u8", true, true},
		{"http://localhost:9191/other", true, false}, {"http://localhost:9191/master.m3u8?q", true, false},
		{"http://localhost/master.m3u8", true, false},
	} {
		u, err := url.Parse(tt.raw)
		if err != nil {
			t.Fatal(err)
		}
		if ValidSource(u, tt.local) != tt.ok {
			t.Errorf("unexpected for %s (%t)", tt.raw, tt.local)
		}
	}
}

func TestPlaylistScopesAndQualities(t *testing.T) {
	base, _ := url.Parse("http://localhost:5989/master.m3u8")
	p, err := NewRelay(base, true)
	if err != nil {
		t.Fatal(err)
	}
	defer p.Close()
	master := "#EXTM3U\n#EXT-X-MEDIA:TYPE=AUDIO,URI=\"/audio.m3u8\"\n#EXT-X-STREAM-INF:BANDWIDTH=900000,RESOLUTION=3840x2160\nhigh.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=400000,RESOLUTION=1920x1080\nlow.m3u8\n"
	p.Limit(1080)
	got, err := p.Playlist(base, master)
	if err != nil || strings.Contains(got, "localhost") || strings.Contains(got, "3840") || !strings.Contains(got, "1920") || strings.Count(got, "http://127.0.0.1:") != 2 || len(p.Qualities()) != 2 {
		t.Fatalf("bad master %q %v", got, err)
	}
	for _, unsafe := range []string{"file:///tmp/a", "http://127.0.0.1:9980/admin", "http://192.168.1.2/a", "http://localhost:5989/settings", "http://localhost:5989/../settings.m3u8", "#EXT-X-KEY:METHOD=AES-128,URI=\"file:///x\""} {
		if _, err := p.Playlist(base, "#EXTM3U\n"+unsafe+"\n"); err == nil {
			t.Errorf("allowed %s", unsafe)
		}
	}
}

func TestYouTubeExpandedHLSIgnoresCondensedMarkerAndRoutesEveryFragment(t *testing.T) {
	base, _ := url.Parse("http://localhost:5989/master.m3u8")
	p, e := NewRelay(base, true)
	if e != nil {
		t.Fatal(e)
	}
	defer p.Close()
	media := "#EXTM3U\n#YT-EXT-CONDENSED-URL:BASE-URI=\"https://example.org/video\",PARAMS=\"sq,itag\",PREFIX=\"s/\"\n#EXT-X-MAP:URI=\"https://example.org/init.mp4\"\n#EXTINF:6.0,\nhttps://example.org/video/sq/0/itag/12\n#EXT-X-ENDLIST\n"
	out, e := p.Playlist(base, media)
	if e != nil || strings.Contains(out, "example.org") || strings.Count(out, "http://127.0.0.1:") != 2 {
		t.Fatalf("%s %v", out, e)
	}
}
func TestPlaylistRejectsNonPlaylistAndOversizedURLs(t *testing.T) {
	u, _ := url.Parse("https://media.example.org/a.m3u8")
	p, err := NewRelay(u, false)
	if err != nil {
		t.Fatal(err)
	}
	defer p.Close()
	for _, body := range []string{"#EXTM3U-with-garbage\ns.m3u8\n", "#EXTM3U\n#EXT-X-MEDIA:TYPE=AUDIO,URI = \"other.m3u8\"\n", "#EXTM3U\n#EXT-X-STREAM-INF:RESOLUTION=640x360\nvideo\x00.m3u8\n", "#EXTM3U\n" + strings.Repeat("a", 65536) + "\n"} {
		if _, err := p.Playlist(u, body); err == nil {
			t.Fatal("unsupported reference or malformed playlist accepted")
		}
	}
}

// AirPlay's local FCUP master uses nested paths for both the video
// variants and the alternate audio tracks. Only this helper owns them.
func TestAirPlayNestedRenditions(t *testing.T) {
	base, _ := url.Parse("http://localhost:5989/master.m3u8")
	p, err := NewRelay(base, true)
	if err != nil {
		t.Fatal(err)
	}
	defer p.Close()
	var master strings.Builder
	master.WriteString("#EXTM3U\n#EXT-X-INDEPENDENT-SEGMENTS\n")
	for _, lang := range []string{"en", "zh"} {
		master.WriteString(`#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio",NAME="` + lang + `",URI="http://localhost:5989/itag/140/track/` + strings.Repeat(lang, 24) + `/playlist0.m3u8"` + "\n")
	}
	for _, codec := range []string{"avc1", "vp09"} {
		for _, size := range []string{"1920x1080", "1280x720", "854x480"} {
			master.WriteString(`#EXT-X-STREAM-INF:BANDWIDTH=3000000,RESOLUTION=` + size + `,CODECS="` + codec + `",AUDIO="audio"` + "\nhttp://localhost:5989/" + codec + "/" + size + "/playlist0.m3u8\n")
		}
	}
	out, err := p.Playlist(base, master.String())
	if err != nil || strings.Count(out, "http://127.0.0.1:") != 3 || strings.Contains(out, "localhost") || len(p.Qualities()) != 3 {
		t.Fatalf("nested FCUP master rejected or incomplete: %v, %d local tracks", err, strings.Count(out, "http://127.0.0.1:"))
	}
	for _, path := range []string{
		"/itag/../main.m3u8", "/itag/./main.m3u8", "/itag/%2e%2e/main.m3u8", "/itag/123%2fhidden/main.m3u8",
		"/itag//main.m3u8", "/itag/a.m3u8?other=1", "/itag/a.m3u8#other", "/itag/a.mp4", "/itag/123/settings",
		"http://localhost:5990/itag/123/main.m3u8", "http://127.0.0.1:5989/itag/123/main.m3u8",
	} {
		if _, err := p.Playlist(base, "#EXTM3U\n"+path+"\n"); err == nil {
			t.Errorf("accepted invalid helper route %q", path)
		}
	}
}

func TestAirPlayOpensOnlySelectedVariantAndAssociatedAudio(t *testing.T) {
	base, _ := url.Parse("http://localhost:5989/master.m3u8")
	r, err := NewRelay(base, true)
	if err != nil {
		t.Fatal(err)
	}
	defer r.Close()
	master := `#EXTM3U
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",NAME="one",URI="a/one.m3u8"
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="b",NAME="two",URI="b/two.m3u8"
#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="s",NAME="en",URI="sub/en.m3u8"
#EXT-X-STREAM-INF:BANDWIDTH=3000000,RESOLUTION=1920x1080,CODECS="avc1,mp4a",AUDIO="a",SUBTITLES="s"
video/full.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=2000000,RESOLUTION=1920x1080,CODECS="vp09,mp4a",AUDIO="b",SUBTITLES="s"
video/vp9.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=5000000,RESOLUTION=2560x1440,CODECS="vp09,mp4a",AUDIO="b",SUBTITLES="s"
video/high.m3u8
`
	for _, test := range []struct {
		limit             int
		resolution, group string
	}{{0, "2560x1440", "b"}, {1080, "1920x1080", "a"}, {0, "2560x1440", "b"}} {
		r.Limit(test.limit)
		out, e := r.Playlist(base, master)
		if e != nil || strings.Count(out, "#EXT-X-STREAM-INF:") != 1 || strings.Count(out, "TYPE=AUDIO") != 1 || !strings.Contains(out, `GROUP-ID="`+test.group+`"`) || !strings.Contains(out, test.resolution) || !strings.Contains(out, "TYPE=SUBTITLES") || len(r.Qualities()) != 2 {
			t.Fatalf("limit %d: %v, streams=%d audio=%d choices=%v", test.limit, e, strings.Count(out, "#EXT-X-STREAM-INF:"), strings.Count(out, "TYPE=AUDIO"), r.Qualities())
		}
	}
}
