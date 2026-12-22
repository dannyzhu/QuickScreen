package receiver

import (
	"bytes"
	"image"
	"image/png"
	"testing"
)

func TestWICNormalizesUploadedImages(t *testing.T) {
	var b bytes.Buffer
	if err := png.Encode(&b, image.NewNRGBA(image.Rect(0, 0, 50, 37))); err != nil {
		t.Fatal(err)
	}
	result, err := wicImage(b.Bytes())
	if err != nil {
		t.Fatal(err)
	}
	cfg, err := png.DecodeConfig(bytes.NewReader(result))
	if err != nil || cfg.Width != 50 || cfg.Height != 37 {
		t.Fatal(cfg, err)
	}
	if _, err := wicImage([]byte("truncated")); err == nil {
		t.Fatal("invalid image accepted")
	}
}
