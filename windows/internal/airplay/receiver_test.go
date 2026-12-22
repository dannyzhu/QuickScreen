package airplay_test

import (
	"quickscreen/internal/airplay"
	"testing"
)

func TestReceiverRequiresLocalAddressValidNameAndStableID(t *testing.T) {
	for _, p := range [][3]string{{"", "identity", "127.0.0.1"}, {"name\n", "identity", "127.0.0.1"}, {"name", "", "127.0.0.1"}, {"name", "identity", "203.0.113.2"}} {
		if r, err := airplay.Start(p[0], p[1], p[2], func(airplay.Event) {}); r != nil || err == nil {
			t.Fatalf("unexpected service: %+v", p)
		}
	}
}
