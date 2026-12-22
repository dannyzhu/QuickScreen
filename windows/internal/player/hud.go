package player

import (
	"fmt"
	"math"
	"net/netip"
	"runtime"
	"strings"
	"sync"
	"time"
)

// HUD reports measured intervals only. Never stringify a complete receiver
// event, metadata dictionary, or decoder error on a shared screen.
type HUD struct {
	mu                         sync.Mutex
	prev                       time.Time
	session                    string
	video, audio, frames, nack float64
	rates                      string
	drops, nackRate, dropRate  float64
	telemetry                  systemSample
}
type systemSample struct {
	prev              time.Time
	cpu, active, proc uint64
	lines             string
}

func endpoint(value any) string {
	s, _ := value.(string)
	a, err := netip.ParseAddrPort(s)
	if err != nil || a.Port() == 0 || a.Addr().IsUnspecified() || a.Addr().Zone() != "" {
		return "—"
	}
	return a.String()
}
func label(value any, table map[string]string) string {
	key, _ := value.(string)
	if v := table[strings.ToLower(key)]; v != "" {
		return v
	}
	return "—"
}
func (h *HUD) Text(status Status, source, host, display string, stats map[string]any) string {
	h.mu.Lock()
	defer h.mu.Unlock()
	now := time.Now()
	if _, err := netip.ParseAddr(host); err != nil {
		host = "—"
	}
	var b strings.Builder
	line := func(f string, args ...any) { fmt.Fprintf(&b, f+"\n", args...) }
	line("QuickScreen 性能与链路调试")
	line("目标屏幕  %s", display)
	line("设备信息  %s · %d 核 · %s", strings.Replace(runtime.GOOS, "windows", "Windows", 1), runtime.NumCPU(), strings.ToUpper(runtime.GOARCH))
	line("网络与IP  %s", host)
	if now.Sub(h.telemetry.prev) > time.Second {
		h.telemetry.sample(host)
		h.telemetry.prev = now
	}
	if h.telemetry.lines != "" {
		line("%s", h.telemetry.lines)
	}
	if source != "Direct" || stats == nil {
		h.session = ""
		h.prev = time.Time{}
		h.rates = ""
	}
	if source != "Direct" && source != "DLNA" && source != "AirPlay" {
		line("投屏状态  等待投屏")
		return strings.TrimSpace(b.String())
	}
	mode := ""
	if status.Paused {
		mode = " · 暂停"
	} else if status.Buffering {
		mode = " · 缓冲中"
	} else if status.Playing {
		mode = " · 播放中"
	}
	line("投屏状态  %s%s", source, mode)
	if source == "Direct" && stats != nil {
		n := func(k string) float64 { v, _ := stats[k].(float64); return v }
		num := func(k string) string {
			if _, ok := stats[k].(float64); !ok {
				return "—"
			}
			return fmt.Sprintf("%.0f", n(k))
		}
		dec := func(k string, div float64) string {
			if _, ok := stats[k].(float64); !ok {
				return "—"
			}
			return fmt.Sprintf("%.2f", n(k)/div)
		}
		codec := label(stats["selected_codec"], map[string]string{"h264": "H.264", "h265": "H.265", "hevc": "H.265", "av1": "AV1"})
		enc := label(stats["encoder"], map[string]string{"hardware": "硬编", "software": "软编"})
		line("传入流  %s · %s · %s×%s @ %s fps", codec, enc, num("width"), num("height"), num("target_fps"))
		route := label(stats["transport"], map[string]string{"udp": "UDP", "tcp_fallback": "TCP/TLS"})
		line("视频通道  %s | %s → %s", route, endpoint(stats["video_sender"]), endpoint(stats["video_receiver"]))
		tier := label(stats["video_quality"], map[string]string{"smooth": "流畅", "hd": "高清", "original": "超清原画"})
		abr := label(stats["video_bitrate_mode"], map[string]string{"abr": "ABR", "cbr": "CBR", "vbr": "VBR"})
		line("视频档位  %s · %s · %s fps | 目标 %s kbps · 初始 %s kbps", tier, abr, num("video_fps"), num("video_target_kbps"), num("video_limit_kbps"))
		session, _ := stats["session_id"].(string)
		elapsed := now.Sub(h.prev).Seconds()
		video, audio, frames, nack := n("rx_video_bytes"), n("rx_audio_wire_bytes"), n("rx_video_frames"), n("nack_sent_packets")
		reset := h.prev.IsZero() || session != h.session || video < h.video || audio < h.audio
		if reset || elapsed >= 0.75 {
			h.rates = ""
			h.nackRate, h.dropRate = 0, 0
			if !reset {
				h.nackRate = math.Round(max(0, nack-h.nack) / elapsed)
				h.dropRate = math.Round(max(0, status.drops-h.drops) / elapsed)
				v, a := (video-h.video)*8/elapsed, (audio-h.audio)*8/elapsed
				h.rates = fmt.Sprintf("实收视频 %.2f Mbps · 音频 %.0f kbps | %.1f fps · NACK %.1f/s", v/1e6, a/1e3, (frames-h.frames)/elapsed, (nack-h.nack)/elapsed)
			}
			h.drops = status.drops
			h.prev, h.session, h.video, h.audio, h.frames, h.nack = now, session, video, audio, frames, nack
		}
		if h.rates != "" {
			line("码率带宽  %s", h.rates)
		}
		line("质量延迟  质量 %s | RTT %s ms · 抖动 %s ms", linkGrade(stats, h.nackRate, h.dropRate), dec("rtt_ms", 1), dec("rtt_jitter_ms", 1))
		line("传输统计  接收 %s 包 · 视频 %s 帧 | NACK %s · PLI %s", num("rx_packets"), num("rx_video_frames"), num("nack_sent_packets"), num("force_idr_count"))
		if stats["audio_enabled"] == true || n("audio_sample_rate") > 0 {
			channel := label(stats["audio_transport"], map[string]string{"tls": "独立 TCP/TLS", "udp": "独立 UDP", "shared": "共享 " + route})
			audioCodec := label(stats["audio_codec"], map[string]string{"opus": "Opus · 受限 VBR", "pcm16": "PCM16 · CBR"})
			line("音频通道  %s | %s → %s", channel, endpoint(stats["audio_sender"]), endpoint(stats["audio_receiver"]))
			line("音频编码  %s · %.0f kHz · 目标 %s kbps · 收 %s 帧", audioCodec, n("audio_sample_rate")/1000, num("audio_target_kbps"), num("rx_audio_wire_frames"))
			line("音频接收  抖动 %s ms · 网络缓冲 %s ms · 缺口 %s · 迟到 %s · 乱序 %s · 补偿 %s", dec("audio_jitter_us", 1000), num("audio_jitter_buffer_ms"), num("audio_gaps"), num("rx_audio_late"), num("rx_audio_reordered"), num("rx_audio_plc"))
			line("音频解码  %s ms · 错误 %s", dec("audio_decode_us", 1000), num("audio_decode_errors"))
		} else {
			line("音频通道  关闭")
		}
	} else {
		if status.Duration > 0 {
			line("播放进度  %.1f / %.1f 秒 · %.2f×", status.Position, status.Duration, status.Rate)
		}
		if status.mediaGrade != "" {
			line("质量延迟  质量 %s", status.mediaGrade)
		}
	}
	if status.Details != "" && !strings.Contains(status.Details, "://") {
		line("%s", status.Details)
	}
	return strings.TrimSpace(b.String())
}

// Match ReceiverStreamMetrics.swift. Missing measurements are not zeros.
func linkGrade(stats map[string]any, nack, drops float64) string {
	rtt, hasRTT := stats["rtt_ms"].(float64)
	jitter, hasJitter := stats["rtt_jitter_ms"].(float64)
	if !hasRTT && !hasJitter && nack == 0 && drops == 0 {
		return "—"
	}
	penalty := func(v, a, b, c float64, low, mid, high int) int {
		switch {
		case v > c:
			return high
		case v > b:
			return mid
		case v > a:
			return low
		default:
			return 0
		}
	}
	score := 100 - penalty(rtt, 15, 35, 80, 12, 28, 50) - penalty(jitter, 4, 10, 25, 5, 15, 30) - penalty(nack, 0, 5, 20, 6, 18, 35)
	if drops > 10 {
		score -= 25
	} else if drops > 2 {
		score -= 10
	}
	switch {
	case score >= 85:
		return "优秀"
	case score >= 68:
		return "良好"
	case score >= 45:
		return "一般"
	default:
		return "较差"
	}
}
