package direct

import (
	"bytes"
	"path/filepath"
	"runtime"
	"strings"
	"sync"

	"github.com/ebitengine/purego"
)

func nativePath(name string) string {
	_, file, _, _ := runtime.Caller(0)
	return filepath.Join(filepath.Dir(file), "..", "..", ".mygo", "native", runtime.GOOS+"-"+runtime.GOARCH, name)
}

func bind(target any, name string) error {
	address, err := lookup(name)
	if err != nil {
		return err
	}
	purego.RegisterFunc(target, address)
	return nil
}

type nativeAPI struct {
	decoderSample    func(uintptr, string, string) int32
	reportDiagnostic func(uintptr, uint64, uint32, uint64, int32) int32
	pollDiagnostic   func(uintptr, *uint64, *byte, uintptr) int32
	diagnostics      func(uintptr, int32) int32
	attachDiagnostic func(uintptr) int32
	diagnosticID     func(uintptr, string) int32
	disconnect       func(uintptr) int32
	free             func(*byte, uintptr)
	video            func(uintptr, uint32, *wireFrame) int32
	audio            func(uintptr, uint32, *wireFrame) int32
	stats            func(uintptr, *byte, uintptr) int32
	event            func(uintptr, uint32, *byte, uintptr) int32
	display          func(uintptr, string) int32
	keyframe         func(uintptr) int32
	preempt          func(uintptr, string) int32
	busy             func(uintptr, *byte) int32
	policy           func(uintptr, *byte, uint8) int32
	codecs           func(uintptr, string) int32
	cert             func(uintptr, *byte, uintptr) int32
	stop             func(uintptr)
	start            func(string, uint16, uint16, *byte, uint8, string, string, *uint16, *uint16) uintptr
	quickCode        func(string, uint16, *byte, uintptr) int32
}

var loadAPI = sync.OnceValues(func() (*nativeAPI, error) {
	a := new(nativeAPI)
	for name, target := range map[string]any{
		"qs_receiver_update_decoder_sample":     &a.decoderSample,
		"qs_receiver_report_diagnostic_decode":  &a.reportDiagnostic,
		"qs_receiver_poll_diagnostic_frame":     &a.pollDiagnostic,
		"qs_receiver_enable_diagnostics":        &a.diagnostics,
		"qs_receiver_attach_diagnostic_decoder": &a.attachDiagnostic,
		"qs_receiver_set_diagnostic_id":         &a.diagnosticID,
		"qs_receiver_force_disconnect":          &a.disconnect,
		"qs_bytes_free":                         &a.free,
		"qs_receiver_poll_video_frame":          &a.video,
		"qs_receiver_poll_audio_frame":          &a.audio,
		"qs_receiver_get_stats_json":            &a.stats,
		"qs_receiver_poll_event":                &a.event,
		"qs_receiver_set_display_state":         &a.display,
		"qs_receiver_request_keyframe":          &a.keyframe,
		"qs_receiver_preempt_active":            &a.preempt,
		"qs_receiver_set_external_busy":         &a.busy,
		"qs_receiver_update_policy":             &a.policy,
		"qs_receiver_set_supported_codecs":      &a.codecs,
		"qs_receiver_get_cert_sha256":           &a.cert,
		"qs_receiver_stop":                      &a.stop,
		"qs_receiver_start_with_tls":            &a.start,
		"qs_quick_code_encode":                  &a.quickCode,
	} {
		if err := bind(target, name); err != nil {
			return nil, err
		}
	}
	return a, nil
})

func cText(buf []byte) string {
	s, _, _ := bytes.Cut(buf, []byte{0})
	return string(s)
}

// QuickCode uses the same address ranges and checksum as QuickScreen senders.
func QuickCode(ip string, port uint16) string {
	a, err := loadAPI()
	var out [32]byte
	if err != nil || strings.ContainsRune(ip, 0) || a.quickCode(ip, port, &out[0], uintptr(len(out))) != 0 {
		return ""
	}
	return cText(out[:])
}
