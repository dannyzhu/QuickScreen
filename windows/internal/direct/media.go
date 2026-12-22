package direct

import (
	"bytes"
	"unsafe"
)

// Frame.Data is owned by Go and remains valid after polling the next frame.
// Audio is interleaved 48 kHz stereo S16LE, including negotiated Opus streams.
// Video is an Annex B access unit. PTS is the sender's millisecond clock.
type Frame struct {
	Data        []byte
	PTS, ID     uint32
	Key, Config bool
}

// QsMediaFrame in core/include/quickscreen_core.h.
type wireFrame struct {
	packetType, key, config, reserved uint8
	id, pts                           uint32
	data                              *byte
	length                            uintptr
}

func (r *Receiver) pollFrame(timeoutMS uint32, poll func(uintptr, uint32, *wireFrame) int32) (Frame, bool) {
	var f wireFrame
	if poll(r.handle.Load(), timeoutMS, &f) != 1 || f.data == nil {
		return Frame{}, false
	}
	defer r.api.free(f.data, f.length)
	if f.length == 0 || f.length > 64<<20 {
		return Frame{}, false
	}
	data := bytes.Clone(unsafe.Slice(f.data, f.length))
	return Frame{Data: data, PTS: f.pts, ID: f.id, Key: f.key != 0, Config: f.config != 0}, true
}

// PollAudio and PollVideo have independent native queues; drive each on its
// own goroutine so video decode or rendering can never block audio delivery.
func (r *Receiver) PollAudio(timeoutMS uint32) (Frame, bool) {
	return r.pollFrame(timeoutMS, r.api.audio)
}

func (r *Receiver) PollVideo(timeoutMS uint32) (Frame, bool) {
	return r.pollFrame(timeoutMS, r.api.video)
}

// AccessUnits belongs to one video stream. Parameters can arrive separately
// or in the same Annex B access unit as the IDR. Never swallow a picture.
type AccessUnits struct{ parameters []byte }

func (a *AccessUnits) Prepare(f *Frame) bool {
	if f.Config && !f.Key {
		if len(a.parameters)+len(f.Data) <= 1<<20 {
			a.parameters = append(a.parameters, f.Data...)
		} else {
			a.parameters = nil
		}
		return false
	}
	if f.Key && len(a.parameters) > 0 {
		f.Data = append(a.parameters, f.Data...)
		a.parameters = nil
	}
	return true
}
