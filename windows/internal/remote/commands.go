package remote

import (
	"io"
	"net/http"
	"slices"
	"strconv"
	"time"
)

func (s *Server) admit() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	if time.Since(s.window) >= time.Second {
		s.count = 0
		s.window = time.Now()
	}
	s.count++
	return s.count <= 20
}
func valid(action, value string, v Status) bool {
	switch action {
	case "end", "resume", "pause":
		return value == ""
	case "mute":
		return value == "true" || value == "false"
	case "aspect":
		return value == "fit" || value == "fill" || value == "stretch"
	case "subtitle":
		i, e := strconv.Atoi(value)
		return e == nil && i >= -1 && i < len(v.Subtitles)
	case "height":
		i, e := strconv.Atoi(value)
		return e == nil && (i == 0 || slices.Contains(v.Heights, i))
	case "volume", "seek", "rate":
		n, e := strconv.ParseFloat(value, 64)
		if e != nil {
			return false
		}
		switch action {
		case "volume":
			return n >= 0 && n <= 1
		case "seek":
			return v.Duration > 0 && n >= 0 && n <= v.Duration
		case "rate":
			return slices.Contains([]float64{1, 1.25, 1.5, 1.75, 2}, n)
		}
	}
	return false
}
func (s *Server) command(w http.ResponseWriter, args map[string]string) {
	if !s.admit() {
		w.WriteHeader(429)
		return
	}
	for k := range args {
		if k != "action" && k != "value" {
			w.WriteHeader(400)
			return
		}
	}
	a, value := args["action"], args["value"]
	var state Status
	switch a {
	case "pause", "resume", "rate", "seek", "subtitle", "height":
		var err error
		state, err = s.handle("status", "")
		if err != nil || !state.Media {
			w.WriteHeader(409)
			return
		}
	}
	if !valid(a, value, state) {
		w.WriteHeader(400)
		return
	}
	if !s.Active() {
		w.WriteHeader(410)
		return
	}
	v, err := s.handle(a, value)
	if a == "end" && err == nil {
		s.Close()
		io.WriteString(w, `{"ended":true}`)
		return
	}
	writeStatus(w, v, err)
}
