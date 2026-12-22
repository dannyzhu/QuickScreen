package dlna

import (
	"errors"
	"golang.org/x/net/ipv4"
	"net"
	"strings"
	"time"
)

var group = &net.UDPAddr{IP: net.IPv4(239, 255, 255, 250), Port: 1900}

func (r *Renderer) discover(ip net.IP) error {
	ifaces, err := net.Interfaces()
	if err != nil {
		return err
	}
	for _, iface := range ifaces {
		addrs, _ := iface.Addrs()
		for _, addr := range addrs {
			if nw, ok := addr.(*net.IPNet); ok && ip.Equal(nw.IP) {
				c, err := net.ListenMulticastUDP("udp4", &iface, group)
				if err != nil {
					return err
				}
				packet := ipv4.NewPacketConn(c)
				if err = packet.SetMulticastInterface(&iface); err != nil {
					c.Close()
					return err
				}
				// ListenMulticastUDP disables local loopback. Winsock applies
				// this option to the receiver, including on 127.0.0.1.
				if ip.IsLoopback() {
					if err = packet.SetMulticastLoopback(true); err != nil {
						c.Close()
						return err
					}
				}
				r.ssdp = c
				r.targets = []string{r.udn, "upnp:rootdevice", rendererType}
				for _, s := range services {
					r.targets = append(r.targets, s.urn())
				}
				r.advertise("alive")
				go r.search()
				return nil
			}
		}
	}
	return errors.New("no interface for DLNA discovery")
}
func (r *Renderer) headers(target string) string {
	usn := r.udn
	if target != r.udn {
		usn += "::" + target
	}
	return "CACHE-CONTROL: max-age=90\r\nLOCATION: " + r.location + "\r\nSERVER: " + serverID + "\r\nUSN: " + usn + "\r\n\r\n"
}
func (r *Renderer) advertise(status string) {
	for _, t := range r.targets {
		r.ssdp.WriteToUDP([]byte("NOTIFY * HTTP/1.1\r\nHOST: "+group.String()+"\r\nNT: "+t+"\r\nNTS: ssdp:"+status+"\r\n"+r.headers(t)), group)
	}
}
func (r *Renderer) search() {
	buf := make([]byte, 4096)
	next := time.Now().Add(25 * time.Second)
	for r.ctx.Err() == nil {
		if !time.Now().Before(next) {
			r.advertise("alive")
			next = time.Now().Add(25 * time.Second)
		}
		r.ssdp.SetReadDeadline(next)
		n, peer, err := r.ssdp.ReadFromUDP(buf)
		if err != nil {
			if timeout, ok := err.(net.Error); ok && timeout.Timeout() {
				continue
			}
			return
		}
		if n >= len(buf) || !local(peer.IP) || peer.Port < 1024 || !strings.HasPrefix(string(buf[:n]), "M-SEARCH * HTTP/1.1\r\n") {
			continue
		}
		var man, st string
		for _, line := range strings.Split(string(buf[:n]), "\r\n") {
			k, v, ok := strings.Cut(line, ":")
			if !ok {
				continue
			}
			switch strings.ToLower(k) {
			case "man":
				man = strings.TrimSpace(v)
			case "st":
				st = strings.TrimSpace(v)
			}
		}
		if !strings.EqualFold(man, `"ssdp:discover"`) {
			continue
		}
		for _, t := range r.targets {
			if strings.EqualFold(st, t) || strings.EqualFold(st, "ssdp:all") {
				r.ssdp.WriteToUDP([]byte("HTTP/1.1 200 OK\r\nEXT:\r\nST: "+t+"\r\n"+r.headers(t)), peer)
			}
		}
	}
}
