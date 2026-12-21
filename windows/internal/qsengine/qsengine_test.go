package qsengine_test

import (
	"context"
	"encoding/json"
	"testing"
	"time"

	"quickscreen/internal/qsengine"
)

func TestEngineDemoLifecycle(t *testing.T) {
	eng, err := qsengine.NewEngine()
	if err != nil {
		t.Fatalf("NewEngine failed: %v", err)
	}

	_ = eng.RecoverStaleMute()

	initialJSON, err := eng.Start("1.0.25", true)
	if err != nil {
		t.Fatalf("Start failed: %v", err)
	}

	var raw map[string]any
	if err := json.Unmarshal([]byte(initialJSON), &raw); err != nil {
		t.Fatalf("unmarshal initial state JSON: %v", err)
	}
	if raw["appVersion"] != "1.0.25" {
		t.Fatalf("expected appVersion 1.0.25, got %v", raw["appVersion"])
	}
	if raw["audioToTvEnabled"] != false {
		t.Fatalf("expected audioToTvEnabled default false, got %v", raw["audioToTvEnabled"])
	}
	if raw["audioQualityHz"] != float64(24000) {
		t.Fatalf("unexpected default audio quality: %v", raw["audioQualityHz"])
	}
	for _, hz := range []uint32{16000, 32000, 48000, 24000} {
		data, err := eng.SetAudioQuality(context.Background(), hz)
		if err != nil {
			t.Fatal(err)
		}
		var state map[string]any
		if err := json.Unmarshal([]byte(data), &state); err != nil {
			t.Fatal(err)
		}
		if state["audioQualityHz"] != float64(hz) || state["audioToTvEnabled"] != false {
			t.Fatalf("quality change did not preserve the audio route at %d", hz)
		}
	}

	if raw["autoReduceResolution"] != false {
		t.Fatalf("expected automatic downscaling off by default, got %v", raw["autoReduceResolution"])
	}
	for _, fps := range []uint32{20, 24, 15, 30, 99, 0} {
		data, err := eng.SetFixedFPS(fps)
		if err != nil {
			t.Fatal(err)
		}
		var state map[string]any
		if err := json.Unmarshal([]byte(data), &state); err != nil {
			t.Fatal(err)
		}
		expected := fps
		if expected == 99 {
			expected = 0
		}
		if state["fixedFps"] != float64(expected) {
			t.Fatalf("fixedFps got %v", state["fixedFps"])
		}
	}
	for _, enabled := range []bool{true, false} {
		data, err := eng.SetAutoReduceResolution(enabled)
		if err != nil {
			t.Fatalf("SetAutoReduceResolution(%v): %v", enabled, err)
		}
		var state map[string]any
		if err := json.Unmarshal([]byte(data), &state); err != nil {
			t.Fatal(err)
		}
		if state["autoReduceResolution"] != enabled {
			t.Fatalf("expected autoReduceResolution=%v, got %v", enabled, state["autoReduceResolution"])
		}
	}

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	// Switch mode to mirror + fit_16x9 and verify JSON normalization
	mirrorJSON, err := eng.SwitchMode(ctx, "mirror")
	if err != nil {
		t.Fatalf("SwitchMode(mirror): %v", err)
	}
	if err := json.Unmarshal([]byte(mirrorJSON), &raw); err != nil {
		t.Fatalf("unmarshal mirror state: %v", err)
	}
	if raw["selectedMode"] != "mirror" {
		t.Fatalf("expected selectedMode=mirror, got %v", raw["selectedMode"])
	}

	fitJSON, err := eng.UpdateMirrorAspectMode(ctx, "fit_16x9")
	if err != nil {
		t.Fatalf("UpdateMirrorAspectMode(fit_16x9): %v", err)
	}
	if err := json.Unmarshal([]byte(fitJSON), &raw); err != nil {
		t.Fatalf("unmarshal fit_16x9 state: %v", err)
	}
	if raw["mirrorAspectMode"] != "fit_16x9" {
		t.Fatalf("expected mirrorAspectMode=fit_16x9, got %v", raw["mirrorAspectMode"])
	}

	// Toggle favorite on demo-tv-1080 and verify real-time starredDeviceIds update
	favJSON, err := eng.ToggleFavorite("demo-tv-1080")
	if err != nil {
		t.Fatalf("ToggleFavorite: %v", err)
	}
	if err := json.Unmarshal([]byte(favJSON), &raw); err != nil {
		t.Fatalf("unmarshal fav state: %v", err)
	}
	starred, _ := raw["starredDeviceIds"].([]any)
	foundStarred := false
	for _, id := range starred {
		if id == "demo-tv-1080" {
			foundStarred = true
			break
		}
	}
	if !foundStarred {
		t.Fatalf("expected demo-tv-1080 in starredDeviceIds, got %v", starred)
	}

	// Refresh shareable windows (mock preview backend)
	winJSON, err := eng.RefreshShareableWindows(ctx)
	if err != nil {
		t.Fatalf("RefreshShareableWindows: %v", err)
	}
	if err := json.Unmarshal([]byte(winJSON), &raw); err != nil {
		t.Fatalf("unmarshal windows state: %v", err)
	}
	wins, _ := raw["shareableWindows"].([]any)
	if len(wins) == 0 {
		t.Fatalf("expected mock shareableWindows to be non-empty")
	}

	// Invalid quick code should return status="invalid" with Chinese error copy
	qc, err := eng.ConnectQuickCode(ctx, "BAD")
	if err != nil {
		t.Fatalf("ConnectQuickCode returned transport err instead of outcome: %v", err)
	}
	if qc.Status != "invalid" || qc.Error == "" {
		t.Fatalf("expected invalid quick code outcome, got %+v", qc)
	}

	if err := eng.Shutdown(ctx); err != nil {
		t.Fatalf("Shutdown failed: %v", err)
	}
}
