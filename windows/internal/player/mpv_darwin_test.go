package player

import (
	"bytes"
	"github.com/ebitengine/purego"
	"math"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestSyntheticAnnexBDecode(t *testing.T) {
	if os.Getenv("QS_TEST_MPV") == "" {
		t.Skip("requires local libmpv and ffmpeg")
	}
	p := testDecoder(t)
	t.Setenv("DYLD_LIBRARY_PATH", "")
	defer p.Close()
	for _, codec := range []string{"h264", "hevc", "h264"} {
		enc := "x264"
		aud := []byte{0, 0, 0, 1, 9}
		if codec == "hevc" {
			enc = "x265"
			aud = []byte{0, 0, 0, 1, 70, 1}
		}
		video, err := exec.Command("ffmpeg", "-loglevel", "error", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30", "-frames:v", "60", "-an", "-c:v", "lib"+enc, "-preset", "ultrafast", "-tune", "zerolatency", "-"+enc+"-params", "aud=1:keyint=70", "-f", codec, "-").Output()
		if err != nil {
			t.Fatal(err)
		}
		decoded := false
		for i, b := range bytes.Split(video, aud)[1:] {
			if err := p.Video(append(bytes.Clone(aud), b...), codec, uint32(i*33), i == 0); err != nil {
				t.Fatal(err)
			}
			time.Sleep(time.Second / 30)
			if s := p.Status(); s.PictureReady && s.Width == 320 && s.Height == 180 && s.Position > 0 {
				t.Logf("decoded %s by frame %d", codec, i)
				p.Stop()
				decoded = true
				break
			}
		}
		if !decoded {
			t.Fatal("missing dimensions", codec, p.Status())
		}
	}
}

func testDecoder(t *testing.T) *Player {
	lib, err := purego.Dlopen(os.Getenv("QS_TEST_MPV"), purego.RTLD_NOW|purego.RTLD_LOCAL)
	if err != nil {
		t.Fatal(err)
	}
	fn := make(map[string]uintptr)
	for _, s := range mpvSymbols {
		fn[s], err = purego.Dlsym(lib, "mpv_"+s)
		if err != nil {
			t.Fatal(err)
		}
	}
	be, err := openMPV(0, fn)
	if err != nil {
		t.Fatal(err)
	}
	return &Player{backend: be, volume: 100, rate: 1}
}

// The only substitute here is the upstream CDN socket. Playlist parsing,
// range handling, loopback relay and libmpv decoding use production code.
func TestPlayerHLSSyntheticPlaybackAndControls(t *testing.T) {
	if os.Getenv("QS_TEST_MPV") == "" {
		t.Skip("requires local libmpv and ffmpeg")
	}
	p := testDecoder(t)
	defer p.Close()
	t.Setenv("DYLD_LIBRARY_PATH", "")
	dir := t.TempDir()
	for _, rendition := range []struct{ size, file string }{{"384x216", "video.m3u8"}, {"640x360", "high.m3u8"}} {
		cmd := exec.Command("ffmpeg", "-loglevel", "error", "-f", "lavfi", "-i", "testsrc2=size="+rendition.size+":rate=30", "-frames:v", "210", "-an", "-c:v", "libx264", "-preset", "ultrafast", "-g", "30", "-hls_time", "1", "-hls_list_size", "0", "-f", "hls", rendition.file)
		cmd.Dir = dir
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("%v %s", err, out)
		}
	}
	master := "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=900000,RESOLUTION=384x216\nvideo.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=1200000,RESOLUTION=640x360\nhigh.m3u8\n"
	if err := os.WriteFile(filepath.Join(dir, "master.m3u8"), []byte(master), 0600); err != nil {
		t.Fatal(err)
	}
	server := httptest.NewServer(http.FileServer(http.Dir(dir)))
	defer server.Close()
	u, _ := url.Parse("https://media.example.com/master.m3u8")
	relay, err := NewRelay(u, false)
	if err != nil {
		t.Fatal(err)
	}
	relay.client.Transport = localFixture{server.Listener.Addr().String()}
	if err := p.PlayRelay(relay); err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 120; i++ {
		s := p.Status()
		if s.PictureReady && s.Width == 640 && s.Position > 0 && len(s.Qualities) == 2 && s.Qualities[0] == 360 {
			for _, err := range []error{p.Pause(true), p.Rate(1.5), p.Subtitle(0), p.SubtitleStyle("sans", 125, "shadow", 3), p.Aspect("fit"), p.OSD("调试"), p.OSD(""), p.Seek(2), p.Pause(false)} {
				if err != nil {
					t.Fatal(err)
				}
			}
			for j := 0; j < 50; j++ {
				if p.Status().Position >= 2 {
					for _, goal := range []struct{ choice, want int }{{216, 384}, {0, 640}} {
						if err := p.Quality(goal.choice); err != nil {
							t.Fatal(err)
						}
						for k := 0; k < 100; k++ {
							x := p.Status()
							if x.Width == goal.want && x.Position >= 1.95 && x.Rate == 1.5 && x.QualityHeight == goal.choice {
								break
							}
							if k == 99 {
								t.Fatal("quality not restored", goal, x)
							}
							time.Sleep(20 * time.Millisecond)
						}
					}

					p.Stop()
					if p.Status().Playing {
						t.Fatal("still playing")
					}
					return
				}
				time.Sleep(20 * time.Millisecond)
			}
			t.Fatal("seek failed")
		}
		time.Sleep(30 * time.Millisecond)
	}
	t.Fatal(p.Status())
}

type localFixture struct{ host string }

func (f localFixture) RoundTrip(r *http.Request) (*http.Response, error) {
	if r.URL.Host != "media.example.com" {
		return nil, errSource
	}
	original := r
	r = r.Clone(r.Context())
	r.URL.Scheme = "http"
	r.URL.Host = f.host
	res, e := http.DefaultTransport.RoundTrip(r)
	if res != nil {
		res.Request = original
	}
	return res, e
}

func TestSyntheticAnnexBStaticDesktop(t *testing.T) {
	if os.Getenv("QS_TEST_MPV") == "" {
		t.Skip("requires local libmpv and ffmpeg")
	}
	p := testDecoder(t)
	defer p.Close()
	t.Setenv("DYLD_LIBRARY_PATH", "")
	video, err := exec.Command("ffmpeg", "-loglevel", "error", "-f", "lavfi", "-i", "color=size=640x360:rate=30", "-frames:v", "1", "-an", "-c:v", "libx264", "-preset", "ultrafast", "-tune", "zerolatency", "-x264-params", "aud=1:keyint=70", "-f", "h264", "-").Output()
	if err != nil {
		t.Fatal(err)
	}
	aud := []byte{0, 0, 0, 1, 9}
	for i, b := range bytes.Split(video, aud)[1:] {
		if err := p.Video(append(bytes.Clone(aud), b...), "h264", uint32(i*33), i == 0); err != nil {
			t.Fatal(err)
		}
	}
	for i := range 40 {
		if p.Status().Width == 640 {
			t.Log(i*25, "ms")
			return
		}
		time.Sleep(25 * time.Millisecond)
	}
	t.Fatal("sparse frame held", p.Status())
}

func TestDiagnosticSamplesOnlyDecodedFrames(t *testing.T) {
	if os.Getenv("QS_TEST_MPV") == "" {
		t.Skip("requires local libmpv and ffmpeg")
	}
	p := testDecoder(t)
	defer p.Close()
	t.Setenv("DYLD_LIBRARY_PATH", "")
	stream, err := exec.Command("ffmpeg", "-loglevel", "error", "-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=30", "-frames:v", "15", "-an", "-c:v", "libx264", "-preset", "ultrafast", "-tune", "zerolatency", "-x264-params", "aud=1:keyint=30", "-f", "h264", "-").Output()
	if err != nil {
		t.Fatal(err)
	}
	probe := NewDiagnostic(p)
	if _, _, _, ok := probe.Sample(); ok {
		t.Fatal("counted an empty picture")
	}
	aud := []byte{0, 0, 0, 1, 9}
	var count uint32
	for _, b := range bytes.Split(stream, aud)[1:] {
		if err := probe.Submit(append(bytes.Clone(aud), b...)); err != nil {
			t.Fatal(err)
		}
		start := time.Now()
		for time.Since(start) < time.Second/30 {
			if n, us, _, ok := probe.Sample(); ok {
				if n != count+1 || us == 0 {
					t.Fatal(n, us)
				}
				count = n
			}
			time.Sleep(2 * time.Millisecond)
		}
	}
	if count < 12 || count > 15 {
		t.Fatalf("measured %d/15", count)
	}
	t.Logf("measured %d/15", count)
}

func TestMirrorCodecChangeAndStillPicture(t *testing.T) {
	if os.Getenv("QS_TEST_MPV") == "" {
		t.Skip("requires libmpv and ffmpeg")
	}
	p := testDecoder(t)
	defer p.Close()
	t.Setenv("DYLD_LIBRARY_PATH", "")
	for _, codec := range []string{"h264", "hevc", "h264"} {
		enc, aud, width := "x264", []byte{0, 0, 0, 1, 9}, 320
		size := "320x180"
		if codec == "hevc" {
			enc, aud, width = "x265", []byte{0, 0, 0, 1, 70, 1}, 640
			size = "640x360"
		}
		if os.Getenv("QS_TEST_4K") == "1" {
			size, width = "3840x2160", 3840
			if codec == "hevc" {
				size, width = "5120x2880", 5120
			}
		}
		video, err := exec.Command("ffmpeg", "-loglevel", "error", "-f", "lavfi", "-i", "testsrc2=size="+size+":rate=30", "-frames:v", "2", "-an", "-c:v", "lib"+enc, "-preset", "ultrafast", "-tune", "zerolatency", "-"+enc+"-params", "aud=1:keyint=70", "-f", codec, "-").Output()
		if err != nil {
			t.Fatal(err)
		}
		frames := bytes.Split(video, aud)[1:]
		if len(frames) != 2 {
			t.Fatal("expected two access units")
		}
		for i, frame := range frames {
			if _, err := p.MirrorVideo(frame[1:], codec, uint32(33*i), i == 0); err != nil {
				t.Fatal(err)
			}
		}
		for start := time.Now(); ; {
			v := p.Status()
			if v.Width == width && v.Position > 0 {
				break
			}
			if time.Since(start) > 1500*time.Millisecond {
				t.Fatal(codec, v)
			}
			time.Sleep(time.Millisecond * 10)
		}
	}
}

// AirPlay returns a local master and expanded playlists with extensionless
// CDN URLs. Exercise the real HLS demuxer and decoder, including EXT-X-MAP.
func TestYouTubeFragmentedMP4FirstPicture(t *testing.T) {
	if os.Getenv("QS_TEST_MPV") == "" {
		t.Skip("requires libmpv and ffmpeg")
	}
	p := testDecoder(t)
	defer p.Close()
	t.Setenv("DYLD_LIBRARY_PATH", "")
	dir := t.TempDir()
	cmd := exec.Command("ffmpeg", "-loglevel", "error", "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30", "-frames:v", "90", "-an", "-c:v", "libx264", "-preset", "ultrafast", "-g", "30", "-hls_time", "1", "-hls_segment_type", "fmp4", "-hls_segment_filename", "part%d", "-f", "hls", "video.m3u8")
	cmd.Dir = dir
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("%v %s", err, out)
	}
	media, err := os.ReadFile(filepath.Join(dir, "video.m3u8"))
	if err != nil {
		t.Fatal(err)
	}
	media = bytes.ReplaceAll(media, []byte("init.mp4"), []byte("https://media.example.com/init"))
	media = bytes.ReplaceAll(media, []byte("\npart"), []byte("\nhttps://media.example.com/part"))
	cmd = exec.Command("ffmpeg", "-loglevel", "error", "-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo", "-t", "3", "-c:a", "aac", "-hls_time", "1", "-hls_segment_filename", "audio%d.ts", "-f", "hls", "audio.m3u8")
	cmd.Dir = dir
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("%v %s", err, out)
	}
	audio, err := os.ReadFile(filepath.Join(dir, "audio.m3u8"))
	if err != nil {
		t.Fatal(err)
	}
	audio = bytes.ReplaceAll(audio, []byte("\naudio"), []byte("\nhttps://media.example.com/audio"))
	p.backend.set("ao", "null")
	p.Volume(0, true)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/master.m3u8":
			w.Write([]byte(`#EXTM3U
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",NAME="audio",DEFAULT=YES,URI="itag/140/language/one/playlist0.m3u8"
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="b",NAME="other",URI="unused/audio.m3u8"
#EXT-X-STREAM-INF:BANDWIDTH=900000,CODECS="avc1.42e01e,mp4a.40.2",RESOLUTION=384x216,AUDIO="b"
unused/low.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=1500000,CODECS="avc1.42e01e,mp4a.40.2",RESOLUTION=640x360,AUDIO="a"
itag/123/playlist0.m3u8
`))
		case "/unused/audio.m3u8", "/unused/low.m3u8":
			t.Error("probed an unselected rendition")
			http.NotFound(w, r)
		case "/itag/140/language/one/playlist0.m3u8":
			w.Write(audio)
		case "/itag/123/playlist0.m3u8":
			w.Write(media)
		case "/init":
			http.ServeFile(w, r, filepath.Join(dir, "init.mp4"))
		default:
			http.FileServer(http.Dir(dir)).ServeHTTP(w, r)
		}
	}))
	defer server.Close()
	u, _ := url.Parse("http://localhost:" + strings.TrimPrefix(server.URL, "http://127.0.0.1:") + "/master.m3u8")
	for _, start := range []float64{0, 1.25} {
		relay, err := NewRelay(u, true)
		if err != nil {
			t.Fatal(err)
		}
		relay.client.Transport = ytFixture{server.Listener.Addr().String(), relay.client.Transport}
		if err := p.playRelayAt(relay, start); err != nil {
			t.Fatal(err)
		}
		var decoded bool
		for deadline := time.Now().Add(3 * time.Second); time.Now().Before(deadline); {
			s := p.Status()
			if s.Width == 640 && s.Height == 360 && s.Position > 0 && len(s.Qualities) == 2 && p.backend.get("audio-codec-name") == "aac" {
				if s.Position < start-0.1 {
					t.Fatalf("decoded from zero before resume: %v", s.Position)
				}
				decoded = true
				break
			}
			if s.Ended {
				break
			}
			time.Sleep(20 * time.Millisecond)
		}
		if !decoded {
			t.Fatalf("no first picture: %+v", p.Status())
		}
		p.Stop()
	}
}

type ytFixture struct {
	host   string
	helper http.RoundTripper
}

func (f ytFixture) RoundTrip(r *http.Request) (*http.Response, error) {
	if r.URL.Hostname() == "localhost" {
		return f.helper.RoundTrip(r)
	}
	return localFixture{f.host}.RoundTrip(r)
}

func TestAirPlayAutomaticHandoffAndTiming(t *testing.T) {
	testAirPlayHandoff(t, false)
}

func TestAirPlayManualHandoff(t *testing.T) {
	testAirPlayHandoff(t, true)
}

func testAirPlayHandoff(t *testing.T, manual bool) {
	if os.Getenv("QS_TEST_MPV") == "" {
		t.Skip("requires libmpv and ffmpeg")
	}
	p := testDecoder(t)
	defer p.Close()
	t.Setenv("DYLD_LIBRARY_PATH", "")
	dir := t.TempDir()
	// Set when the fixture encoder has libvpx and this Mac can decode
	// H.264 in hardware. Exercise the YouTube AVC to VP9 route.
	useVP9 := os.Getenv("QS_TEST_VP9") == "1"
	lowSize, lowWidth := "640x360", 640
	target := "avc1.42"
	highSize, height := "1280x720", 720
	if useVP9 {
		target = "vp09.00.40.08"
		if os.Getenv("QS_TEST_4K") == "1" {
			lowSize, lowWidth = "1920x1080", 1920
			highSize, height, target = "3840x2160", 2160, "vp09.00.50.08"
		}
	}
	for _, track := range []struct{ name, size string }{{"low", lowSize}, {"high", highSize}} {
		cmd := exec.Command("ffmpeg", "-loglevel", "error", "-f", "lavfi", "-i", "testsrc2=size="+track.size+":rate=30", "-frames:v", "240", "-an", "-c:v", "libx264", "-preset", "ultrafast", "-g", "30", "-hls_time", "1", "-hls_list_size", "0", "-f", "hls", track.name+".m3u8")
		if track.name == "high" && useVP9 {
			cmd = exec.Command("ffmpeg", "-loglevel", "error", "-f", "lavfi", "-i", "testsrc2=size="+track.size+":rate=30", "-frames:v", "240", "-an", "-c:v", "libvpx-vp9", "-deadline", "realtime", "-cpu-used", "8", "-threads", "6", "-g", "30", "-hls_time", "1", "-hls_list_size", "0", "-hls_segment_type", "fmp4", "-f", "hls", "high.m3u8")
		}
		cmd.Dir = dir
		if out, e := cmd.CombinedOutput(); e != nil {
			t.Fatal(string(out), e)
		}
	}
	mk := func(name string) []byte {
		data, e := os.ReadFile(filepath.Join(dir, name+".m3u8"))
		if e != nil {
			t.Fatal(e)
		}
		data = bytes.ReplaceAll(data, []byte("init.mp4"), []byte("https://media.example.com/init.mp4"))
		return bytes.ReplaceAll(data, []byte("\n"+name), []byte("\nhttps://media.example.com/"+name))
	}
	cmd := exec.Command("ffmpeg", "-loglevel", "error", "-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo", "-t", "8", "-c:a", "aac", "-hls_time", "1", "-hls_list_size", "0", "-hls_segment_filename", "audio%d.ts", "-f", "hls", "audio.m3u8")
	cmd.Dir = dir
	if out, e := cmd.CombinedOutput(); e != nil {
		t.Fatal(string(out), e)
	}
	p.backend.set("ao", "null")
	p.Volume(0, true)
	low, high, audio := mk("low"), mk("high"), mk("audio")
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/master.m3u8":
			w.Header().Set("X-QuickScreen-FCUP-Ms", "139")
			w.Write([]byte(`#EXTM3U
#EXT-X-INDEPENDENT-SEGMENTS
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",NAME="audio",DEFAULT=YES,URI="audio.m3u8"
#EXT-X-STREAM-INF:BANDWIDTH=4000000,RESOLUTION=` + lowSize + `,CODECS="avc1.42,mp4a.40.2",AUDIO="a"
low.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=22000000,RESOLUTION=` + highSize + `,CODECS="` + target + `,mp4a.40.2",AUDIO="a"
high.m3u8
`))
		case "/audio.m3u8":
			w.Write(audio)
		case "/low.m3u8":
			w.Write(low)
		case "/high.m3u8":
			w.Write(high)
		default:
			http.FileServer(http.Dir(dir)).ServeHTTP(w, r)
		}
	}))
	defer server.Close()
	u, _ := url.Parse("http://localhost:" + strings.TrimPrefix(server.URL, "http://127.0.0.1:") + "/master.m3u8")
	relay, e := NewRelay(u, true)
	if e != nil {
		t.Fatal(e)
	}
	relay.client.Transport = ytFixture{server.Listener.Addr().String(), relay.client.Transport}
	if e := p.PlayRelay(relay); e != nil {
		t.Fatal(e)
	}
	var started bool
	var last float64
	for deadline := time.Now().Add(8 * time.Second); time.Now().Before(deadline); {
		s := p.Status()
		if s.Width == lowWidth && s.Position > 0 {
			if manual && !started {
				if err := p.Quality(height); err != nil {
					t.Fatal(err)
				}
			}
			started = true
		}
		if manual && started && s.Height == height && s.QualityHeight == height && s.Position > 0.5 {
			if useVP9 && s.Codec != "vp9" {
				t.Fatal("unexpected codec", s.Codec)
			}
			t.Logf("manual decoded %dx%d %s", s.Width, s.Height, s.Codec)
			return
		}
		if !manual && started && (s.Ended || s.Position+0.12 < last) {
			t.Fatal("discontinuity", last, s)
		}
		last = s.Position
		if s.Height == height && started && s.Position > 1.8 && p.up.done && strings.Contains(s.Details, "139 ms") && !strings.Contains(s.Details, "example.com") {
			if p.backend.get("vid") == p.up.prior || useVP9 && s.Codec != "vp9" {
				t.Fatal("upgrade reverted")
			}
			if p.backend.get("audio-codec-name") != "aac" || p.backend.get("avsync") == "" || math.Abs(number(p.backend.get("avsync"))) > 0.1 {
				t.Fatal("lost sync", p.backend.get("avsync"))
			}
			t.Log("A/V offset", p.backend.get("avsync"))
			t.Logf("upshift %.3f s · %s", s.Position, s.Details)
			return
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatal("no upgrade", p.Status())
}
