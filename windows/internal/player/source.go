package player

import (
	"net/netip"
	"net/url"
	"regexp"
	"strconv"
	"strings"
)

var domain = regexp.MustCompile(`^[a-z0-9.-]+\.[a-z][a-z0-9-]*$`)

// ValidSource restricts private senders to literal IPv4. A trusted local
// playlist is accepted only after its port has been checked by the AirPlay adapter.
func ValidSource(u *url.URL, local bool) bool {
	if u == nil || (u.Scheme != "http" && u.Scheme != "https") || u.User != nil || len(u.String()) > 16384 || strings.Contains(u.String(), "\\") {
		return false
	}
	host := strings.ToLower(u.Hostname())
	if u.Port() != "" {
		if v, e := strconv.ParseUint(u.Port(), 10, 16); e != nil || v == 0 {
			return false
		}
	}
	if local {
		return u.Scheme == "http" && u.Host == "localhost:"+u.Port() && u.Port() != "" && u.RequestURI() == "/master.m3u8" && u.Fragment == ""
	}
	if ip, err := netip.ParseAddr(host); err == nil {
		return ip.Is4() && ip.IsGlobalUnicast() && ip.As4()[0] > 0 && ip.As4()[0] < 224
	}
	return domain.MatchString(host) && !strings.HasSuffix(host, ".local") && !strings.HasSuffix(host, ".internal") && !strings.HasSuffix(host, ".localhost")
}
