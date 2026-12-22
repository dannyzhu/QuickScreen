package receiver

import (
	"bytes"
	"embed"
	"encoding/json"
	"golang.org/x/image/draw"
	_ "golang.org/x/image/webp"
	"image"
	_ "image/jpeg"
	"image/png"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
)

//go:embed wallpapers/*.jpg
var stock embed.FS
var builtin = []string{"alpine.jpg", "coast.jpg", "dunes.jpg"}

type gallery struct {
	Logo       string
	Wallpapers []string
}

func (s *Service) mediaPath(id string) string { return filepath.Join(s.dir, "media", id) }
func (s *Service) loadMedia() {
	var m gallery
	data, e := os.ReadFile(s.mediaPath("index.json"))
	if e != nil || json.Unmarshal(data, &m) != nil || len(m.Wallpapers) > 50 {
		return
	}
	for _, key := range append(slices.Clone(m.Wallpapers), m.Logo) {
		if key != "" && (len(key) != 48 || strings.Trim(key, "0123456789abcdef") != "") {
			return
		}
	}
	s.media = m
}
func (s *Service) Image(id string) []byte {
	if slices.Contains(builtin, id) {
		data, _ := stock.ReadFile("wallpapers/" + id)
		return data
	}
	s.mu.Lock()
	ok := id != "" && (id == s.media.Logo || slices.Contains(s.media.Wallpapers, id))
	s.mu.Unlock()
	if !ok {
		return nil
	}
	b, _ := os.ReadFile(s.mediaPath(id))
	return b
}
func imageData(data []byte, size int) ([]byte, error) {
	info, _, e := image.DecodeConfig(bytes.NewReader(data))
	if e != nil || info.Width <= 0 || info.Height <= 0 || info.Width > 16384 || info.Height > 16384 || info.Width*info.Height > 50000000 {
		return nil, errInvalid
	}
	img, _, e := image.Decode(bytes.NewReader(data))
	if e != nil {
		return nil, e
	}
	if size == 0 {
		return data, nil
	}
	if d := max(info.Width, info.Height); d > size {
		dst := image.NewRGBA(image.Rect(0, 0, max(1, info.Width*size/d), max(1, info.Height*size/d)))
		draw.ApproxBiLinear.Scale(dst, dst.Bounds(), img, img.Bounds(), draw.Src, nil)
		img = dst
	}
	var out bytes.Buffer
	e = png.Encode(&out, img)
	return out.Bytes(), e
}
func (s *Service) changeImage(action string, data []byte) error {
	add := one(action, "POST wallpapers", "POST logo")
	if add {
		if len(data) >= 12 && string(data[4:8]) == "ftyp" && one(string(data[8:12]), "heic", "heix", "mif1", "hevc", "hevx") {
			var err error
			data, err = wicImage(data)
			if err != nil {
				return err
			}
		} else if _, err := imageData(data, 0); err != nil {
			return err
		}
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	next := s.media
	next.Wallpapers = slices.Clone(next.Wallpapers)
	var remove, create string
	switch {
	case add:
		create = token()
		if action == "POST logo" {
			remove = next.Logo
			next.Logo = create
		} else {
			if len(next.Wallpapers) >= 50 {
				return errInvalid
			}
			next.Wallpapers = append(next.Wallpapers, create)
		}
		if e := writeAtomic(s.mediaPath(create), data); e != nil {
			return e
		}
	case action == "DELETE logo":
		remove = next.Logo
		next.Logo = ""
	case action == "POST wallpapers/order":
		var req struct{ IDs []string }
		if json.Unmarshal(data, &req) != nil || len(req.IDs) != len(next.Wallpapers) {
			return errInvalid
		}
		for _, id := range req.IDs {
			i := slices.Index(next.Wallpapers, id)
			if i < 0 {
				return errInvalid
			}
			next.Wallpapers = slices.Delete(next.Wallpapers, i, i+1)
		}
		next.Wallpapers = req.IDs
	case strings.HasPrefix(action, "DELETE wallpapers/"):
		remove = strings.TrimPrefix(action, "DELETE wallpapers/")
		i := slices.Index(next.Wallpapers, remove)
		if i < 0 {
			return errInvalid
		}
		next.Wallpapers = slices.Delete(next.Wallpapers, i, i+1)
	default:
		return errInvalid
	}
	manifest, _ := json.Marshal(next)
	if e := writeAtomic(s.mediaPath("index.json"), manifest); e != nil {
		if create != "" {
			os.Remove(s.mediaPath(create))
		}
		return e
	}
	s.media = next
	if remove != "" {
		os.Remove(s.mediaPath(remove))
	}
	return nil
}
func (s *Service) mediaRequest(w http.ResponseWriter, r *http.Request) bool {
	path, ok := strings.CutPrefix(r.URL.Path, "/api/v1/media/")
	if ok && r.Method == "GET" {
		if key, ok := strings.CutPrefix(path, "thumbnail/"); ok {
			if b, e := imageData(s.Image(key), 512); e == nil {
				w.Header().Set("Content-Type", "image/png")
				w.Write(b)
				return true
			}
		}
	}
	if !ok || r.Method == "GET" {
		w.WriteHeader(404)
		return true
	}
	data, e := io.ReadAll(http.MaxBytesReader(w, r.Body, 24<<20))
	if e != nil || s.changeImage(r.Method+" "+path, data) != nil {
		w.WriteHeader(400)
		return true
	}
	return false
}
