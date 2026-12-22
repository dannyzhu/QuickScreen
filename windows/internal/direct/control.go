package direct

import (
	"encoding/json"
	"strings"
)

// Event only exposes routing and playback metadata, never the sender's name.
type Event struct {
	Type         string `json:"type"`
	SessionID    string `json:"session_id"`
	Codec        string `json:"selected_codec"`
	Mode         string `json:"mode"`
	ID           string `json:"id"`
	Transport    string `json:"transport"`
	Reason       string `json:"reason"`
	Width        int    `json:"width"`
	Height       int    `json:"height"`
	FPS          int    `json:"fps"`
	GraceSeconds int    `json:"grace_period_sec"`
	AudioEnabled bool   `json:"audio_enabled"`
	Enabled      bool   `json:"enabled"`
}

func (r *Receiver) PollEvent(timeoutMS uint32) (Event, bool) {
	var e Event
	var raw [4096]byte
	if r.api.event(r.handle.Load(), timeoutMS, &raw[0], uintptr(len(raw))) != 1 {
		return Event{}, false
	}
	if json.Unmarshal([]byte(cText(raw[:])), &e) != nil {
		return Event{}, false
	}
	return e, true
}

func (r *Receiver) Stats() map[string]any {
	var raw [32768]byte
	var stats map[string]any
	if r.api.stats(r.handle.Load(), &raw[0], uintptr(len(raw))) != 1 || json.Unmarshal([]byte(cText(raw[:])), &stats) != nil {
		return nil
	}
	delete(stats, "client_name")
	delete(stats, "client_id")
	return stats
}

func (r *Receiver) SetDisplayState(state any) error {
	payload, err := json.Marshal(state)
	if err != nil {
		return err
	}
	return status(r.api.display(r.handle.Load(), string(payload)))
}

func (r *Receiver) SetBusy(name string) error {
	if strings.ContainsRune(name, 0) {
		return errInput
	}
	return status(r.api.busy(r.handle.Load(), optional(name)))
}

func (r *Receiver) Preempt(name string) error {
	if strings.ContainsRune(name, 0) {
		return errInput
	}
	return status(r.api.preempt(r.handle.Load(), name))
}

func (r *Receiver) RequestKeyframe() error {
	return status(r.api.keyframe(r.handle.Load()))
}

func (r *Receiver) Disconnect() error {
	return status(r.api.disconnect(r.handle.Load()))
}
