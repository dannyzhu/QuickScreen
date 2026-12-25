package player

import (
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestQuickStartCompatibleVariantKeepsManual4KAndSubtitles(t *testing.T) {
	u, _ := url.Parse("http://localhost:5989/master.m3u8")
	r, e := NewRelay(u, true)
	if e != nil {
		t.Fatal(e)
	}
	defer r.Close()
	master := `#EXTM3U
#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="s",NAME="en",URI="sub/en.m3u8"
#EXT-X-STREAM-INF:BANDWIDTH=16000000,RESOLUTION=3840x2160,CODECS="vp09",SUBTITLES="s"
high.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=3500000,RESOLUTION=1920x1080,CODECS="avc1.640028",SUBTITLES="s"
mid.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=1000000,RESOLUTION=1280x720,CODECS="avc1.640028",SUBTITLES="s"
fast.m3u8
`
	for _, want := range []string{"1920x1080", "3840x2160"} {
		got, err := r.Playlist(u, master)
		if err != nil || !strings.Contains(got, want) || strings.Count(got, "#EXT-X-STREAM-INF:") != 1 || !strings.Contains(got, "TYPE=SUBTITLES") || len(r.Qualities()) != 3 {
			t.Fatalf("wrong start tier %s", want)
		}
		r.Limit(2160)
	}
}

func TestDelayedAirPlayPlaylistAndPrivateTimings(t *testing.T) {
	var n atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		switch req.URL.Path {
		case "/master.m3u8":
			w.Header().Set("X-QuickScreen-FCUP-Ms", "141")
			fmt.Fprintln(w, "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=2000000,RESOLUTION=1920x1080\nprivate-media.m3u8")
		case "/private-media.m3u8":
			if n.Add(1) < 3 {
				w.WriteHeader(503)
				return
			}
			fmt.Fprintln(w, "#EXTM3U\n#EXT-X-ENDLIST")
		default:
			http.NotFound(w, req)
		}
	}))
	defer server.Close()
	u, _ := url.Parse("http://localhost:" + strings.TrimPrefix(server.URL, "http://127.0.0.1:") + "/master.m3u8")
	r, e := NewRelay(u, true)
	if e != nil {
		t.Fatal(e)
	}
	defer r.Close()
	get := func(s string) string {
		resp, e := http.Get(s)
		if e != nil {
			t.Fatal(e)
		}
		defer resp.Body.Close()
		if resp.StatusCode != 200 {
			t.Fatal(resp.StatusCode)
		}
		data, _ := io.ReadAll(resp.Body)
		return string(data)
	}
	now := time.Now()
	get(strings.Split(get(r.URL()), "\n")[2])
	text := r.Diagnostics(now)
	if n.Load() != 3 || !strings.Contains(text, "141 ms") || strings.Contains(text, "private-media") || strings.Contains(text, "http") {
		t.Fatal(text)
	}
}

func TestFailedOpeningChangesTrackAndRespectsManualCeiling(t *testing.T) {
	u, _ := url.Parse("http://localhost:5989/master.m3u8")
	r, e := NewRelay(u, true)
	if e != nil {
		t.Fatal(e)
	}
	defer r.Close()
	master := `#EXTM3U
#EXT-X-STREAM-INF:BANDWIDTH=16000000,RESOLUTION=3840x2160,CODECS="vp09"
high.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=3500000,RESOLUTION=1920x1080,CODECS="avc1.640028"
mid.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=1000000,RESOLUTION=1280x720,CODECS="avc1.640028"
fast.m3u8
`
	r.Limit(1080)
	be := &openingSink{values: map[string]string{"idle-active": "yes"}}
	p := &Player{backend: be, relay: r, started: time.Now(), rate: 1}
	for i, want := range []string{"1920x1080", "1280x720"} {
		got, err := r.Playlist(u, master)
		if err != nil || !strings.Contains(got, want) {
			t.Fatalf("expected %s", want)
		}
		if i == 1 && p.Status().QualityHeight != 720 {
			t.Fatal("failed manual selection must reflect the actual backup")
		}
		p.seen = true
		s := p.Status()
		if i == 0 && (s.Ended || s.StartFailed || !s.Buffering) {
			t.Fatal("gave up before backup", s)
		}
		if i == 1 && (!s.Ended || !s.StartFailed) {
			t.Fatal("retried exhausted variants", s)
		}
	}
}

func TestUpgradeRequiresThroughputDecoderAndAlignedVOD(t *testing.T) {
	u, _ := url.Parse("http://localhost:5989/master.m3u8")
	r, e := NewRelay(u, true)
	if e != nil {
		t.Fatal(e)
	}
	defer r.Close()
	master := `#EXTM3U
#EXT-X-STREAM-INF:BANDWIDTH=16000000,RESOLUTION=3840x2160,CODECS="vp09",AUDIO="a"
high.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=3500000,RESOLUTION=1920x1080,CODECS="avc1.640028",AUDIO="a"
mid.m3u8
`
	sub := `#EXTM3U
#EXTINF:4.000,
https://media.example.com/segment-1.ts
#EXTINF:4.000,
https://media.example.com/segment-2.ts
#EXT-X-ENDLIST`
	if _, err := r.Playlist(u, master); err != nil {
		t.Fatal(err)
	}
	if _, err := r.Playlist(r.current.url, sub); err != nil {
		t.Fatal(err)
	}
	s := Status{Height: 1080, Rate: 1}
	r.segments = 2
	r.bps = 18e6
	if r.nextTrack(s, true).url != nil {
		t.Fatal("insufficient bandwidth headroom")
	}
	r.bps = 30e6
	if r.nextTrack(s, false).url != nil {
		t.Fatal("software 4K upgrade")
	}
	s.Rate = 2
	if r.nextTrack(s, true).url != nil {
		t.Fatal("ignored playback speed")
	}
	s.Rate = 1
	next := r.nextTrack(s, true)
	if next.url == nil || next.height != 2160 {
		t.Fatal("no 4K choice")
	}
	for _, other := range []string{strings.TrimSuffix(sub, "#EXT-X-ENDLIST"), strings.Replace(sub, "#EXTINF:", "#EXT-X-DISCONTINUITY\n#EXTINF:", 1), strings.Replace(sub, "4.000", "3.000", 1), sub} {
		if _, err := r.Playlist(next.url, other); err != nil {
			t.Fatal(err)
		}
		if r.sameTimeline(next) != (other == sub) {
			t.Fatal("invalid timeline decision")
		}
	}
}
