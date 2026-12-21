package app

import (
	"encoding/json"
	"testing"
)

func TestDisplayOptionsOnlyOfferAuthorizedScreensAndKeepOpaqueIDsPrivate(t *testing.T) {
	var s Snapshot
	err := json.Unmarshal([]byte(`{"displayMatch":{"currentId":"secret","choices":[{"id":"secret","width":5120,"height":2880},{"id":"another","width":5120,"height":2880}],"modes":[{"tier":0,"width":3840,"height":2160}],"resolvedScale":150,"options":{"tier":0,"scale":0}}}`), &s)
	if err != nil {
		t.Fatal(err)
	}
	ap := New(s, nil, nil)
	if ap.receiverScreenChoice != "显示器 1 · 5120×2880" || ap.extendPresetChoice != "自动匹配 · 3840×2160" || ap.desktopScaleChoice != "自动 · 150%" {
		t.Fatalf("%+v", ap)
	}
	s.DisplayMatch.Choices = nil
	ap.ApplySnapshot(s)
	if ap.receiverScreenChoice != "" {
		t.Fatal("revoked screen selection still visible")
	}
}
