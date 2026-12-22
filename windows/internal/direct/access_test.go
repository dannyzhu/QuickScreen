package direct

import (
	"bytes"
	"testing"
)

func TestHeaderAndKeyCanShareAnAccessUnit(t *testing.T) {
	var units AccessUnits
	a := Frame{Config: true, Data: []byte{1, 2}}
	b := Frame{Config: true, Key: true, Data: []byte{3, 4}}
	c := Frame{Key: true, Data: []byte{5}}
	if units.Prepare(&a) || !units.Prepare(&b) || !bytes.Equal(b.Data, []byte{1, 2, 3, 4}) || !units.Prepare(&c) || !bytes.Equal(c.Data, []byte{5}) {
		t.Fatal("keyframe lost or stale parameters")
	}
}
