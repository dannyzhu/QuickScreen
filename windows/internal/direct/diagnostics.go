package direct

import (
	"encoding/json"
	"strings"
)

func (r *Receiver) SetDiagnostics(deviceID string, enabled bool) error {
	h := r.handle.Load()
	if enabled {
		if deviceID == "" || strings.ContainsRune(deviceID, 0) {
			return errInput
		}
		if err := status(r.api.diagnosticID(h, deviceID)); err != nil {
			return err
		}
	}
	return status(r.api.diagnostics(h, int32(asFlag(enabled))))
}

// AttachDiagnosticDecoder advertises decode support. Call only when a
// consumer can service PollDiagnostic and ReportDiagnostic in the background.
func (r *Receiver) AttachDiagnosticDecoder() error {
	return status(r.api.attachDiagnostic(r.handle.Load()))
}

// PollDiagnostic returns a run ID and byte count, 0 when waiting, -1 when
// inactive, -2 for insufficient capacity, or -3 to drain the decoder.
func (r *Receiver) PollDiagnostic(buf []byte) (run uint64, n int) {
	if len(buf) == 0 {
		return 0, -2
	}
	n = int(r.api.pollDiagnostic(r.handle.Load(), &run, &buf[0], uintptr(len(buf))))
	return run, n
}

func (r *Receiver) ReportDiagnostic(run uint64, frames uint32, us uint64, hw int) error {
	return status(r.api.reportDiagnostic(r.handle.Load(), run, frames, us, int32(hw)))
}

func (r *Receiver) DecoderSample(sessionID string, sample any) error {
	if strings.ContainsRune(sessionID, 0) {
		return errInput
	}
	payload, err := json.Marshal(sample)
	if err != nil {
		return err
	}
	return status(r.api.decoderSample(r.handle.Load(), sessionID, string(payload)))
}
