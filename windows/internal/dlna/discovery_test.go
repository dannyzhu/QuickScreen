package dlna_test

import (
	"golang.org/x/net/ipv4"
	"net"
	"strings"
	"testing"
	"time"
)

func TestSSDPLoopbackAndMulticast(t *testing.T) {
	r, _ := start(t, nil)
	sock, e := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if e != nil {
		t.Fatal(e)
	}
	defer sock.Close()
	ifaces, _ := net.Interfaces()
	for _, iface := range ifaces {
		if iface.Flags&net.FlagLoopback != 0 {
			if e = ipv4.NewPacketConn(sock).SetMulticastInterface(&iface); e != nil {
				t.Fatal(e)
			}
			break
		}
	}
	for _, host := range []string{"127.0.0.1", "239.255.255.250"} {
		dst := &net.UDPAddr{IP: net.ParseIP(host), Port: 1900}
		_, e = sock.WriteToUDP([]byte("M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 1\r\nST: urn:schemas-upnp-org:device:MediaRenderer:1\r\n\r\n"), dst)
		if e != nil {
			t.Fatal(e)
		}
		sock.SetReadDeadline(time.Now().Add(time.Second))
		b := make([]byte, 2048)
		for {
			n, _, e := sock.ReadFromUDP(b)
			if e != nil {
				t.Fatal(host, e)
			}
			if strings.Contains(string(b[:n]), "LOCATION: "+r.Location()+"\r\n") {
				break
			}
		}
	}
}
