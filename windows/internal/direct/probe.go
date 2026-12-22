//go:build receiverprobe

package direct

import (
	"bytes"
	_ "embed"
	"fmt"
	"net/netip"
	"time"
)

// A single closed GOP: synthetic color bars with a moving white marker,
// 1280x720 H.264 constrained baseline at 30 FPS. Regenerate with:
//
//	ffmpeg -f lavfi -i smptebars=size=1280x720:rate=30 -f lavfi -i color=white:size=40x40:rate=30 \
//	  -filter_complex "overlay=x='620-560*cos(2*PI*t)':y=510" -frames:v 30 -r 30 -c:v libx264 \
//	  -preset veryslow -tune zerolatency -profile:v baseline -threads 1 \
//	  -x264-params aud=1:repeat-headers=1:keyint=30 -bsf:v filter_units=remove_types=6 -f h264 probe.h264
//
//go:embed probe.h264
var probeVideo []byte

// Mirror QsSenderConnectParams and QsConnectResult only for the test command.
type probeParams struct {
	host                       *byte
	port                       uint16
	clientID, clientName, mode *byte
	width, height, fps         uint32
	audio, forceTCP            uint8
	codecs, pin, cert          *byte
	timeout                    uint32
}
type probeResult struct {
	status         int32
	transport      uint32
	udpPort        uint16
	bitrate, grace uint32
	codec          [32]byte
	sessionID      [64]byte
	token          [128]byte
	nonce          [64]byte
	caster         [128]byte
	fingerprint    [80]byte
}

// SendProbe sends exactly five seconds of synthetic video. It does not
// initialize a desktop capture session, record audio or access credentials.
func SendProbe(ip string, port uint16) error {
	addr, err := netip.ParseAddr(ip)
	if err != nil || port == 0 || !(addr.IsLoopback() || addr.IsPrivate() || addr.IsLinkLocalUnicast()) {
		return errInput
	}
	var connect func(*probeParams, *probeResult) uintptr
	var closeSender func(uintptr)
	var send func(uintptr, uint32, uint32, uint8, uint8, *byte, uintptr) int32
	for name, fn := range map[string]any{
		"qs_sender_connect_ex": &connect,
		"qs_sender_disconnect": &closeSender,
		"qs_sender_send_video": &send,
	} {
		if err := bind(fn, name); err != nil {
			return err
		}
	}
	params := probeParams{host: optional(ip), port: port, clientName: optional("QuickScreen Test"), mode: optional("mirror"),
		width: 1280, height: 720, fps: 30, codecs: optional("h264")}
	var result probeResult
	h := connect(&params, &result)
	if h == 0 {
		return fmt.Errorf("Direct connection failed (%d)", result.status)
	}
	defer closeSender(h)
	if cText(result.codec[:]) != "h264" {
		return fmt.Errorf("receiver did not negotiate H.264")
	}
	// Access unit delimiter NALs mark complete frames. Keep each original
	// start code, SPS and PPS intact and repeat the IDR every second.
	delimiter := []byte{0, 0, 0, 1, 9}
	frames := make([][]byte, 0, 30)
	for data := probeVideo; len(data) > len(delimiter); {
		end := bytes.Index(data[len(delimiter):], delimiter)
		if end < 0 {
			frames = append(frames, data)
			break
		}
		end += len(delimiter)
		frames = append(frames, data[:end])
		data = data[end:]
	}
	if len(frames) != 30 {
		return fmt.Errorf("invalid probe frame count %d", len(frames))
	}
	start := time.Now()
	for i := 0; i < 150; i++ {
		f := frames[i%30]
		key := asFlag(i%30 == 0)
		if err := status(send(h, uint32(i+1), uint32(i*1000/30), key, key, &f[0], uintptr(len(f)))); err != nil {
			return err
		}
		time.Sleep(time.Until(start.Add(time.Duration(i+1) * time.Second / 30)))
	}
	return nil
}

// MirrorProbe exposes the same synthetic pictures as an AirPlay-style
// sequence of complete access units without optional leading AUDs.
func MirrorProbe() [][]byte {
	frames := bytes.Split(probeVideo, []byte{0, 0, 0, 1, 9})[1:]
	for i := range frames {
		frames[i] = frames[i][1:]
	}
	return frames
}
