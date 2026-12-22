package dlna

import (
	"fmt"
	"html"
	"strings"
)

type action struct{ name, input, output string }
type service struct {
	name    string
	actions []action
}

var services = []service{
	{"AVTransport", []action{
		{"SetAVTransportURI", "InstanceID CurrentURI CurrentURIMetaData", ""},
		{"Play", "InstanceID Speed", ""},
		{"Pause", "InstanceID", ""},
		{"Stop", "InstanceID", ""},
		{"Seek", "InstanceID Unit Target", ""},
		{"GetTransportInfo", "InstanceID", "CurrentTransportState CurrentTransportStatus CurrentSpeed"},
		{"GetPositionInfo", "InstanceID", "Track TrackDuration TrackMetaData TrackURI RelTime AbsTime RelCount AbsCount"},
		{"GetMediaInfo", "InstanceID", "NrTracks MediaDuration CurrentURI CurrentURIMetaData NextURI NextURIMetaData PlayMedium RecordMedium WriteStatus"},
		{"GetTransportSettings", "InstanceID", "PlayMode RecQualityMode"},
		{"GetDeviceCapabilities", "InstanceID", "PlayMedia RecMedia RecQualityModes"},
		{"GetCurrentTransportActions", "InstanceID", "Actions"},
	}},
	{"RenderingControl", []action{
		{"GetMute", "InstanceID Channel", "CurrentMute"},
		{"SetMute", "InstanceID Channel DesiredMute", ""},
		{"GetVolume", "InstanceID Channel", "CurrentVolume"},
		{"SetVolume", "InstanceID Channel DesiredVolume", ""},
	}},
	{"ConnectionManager", []action{
		{"GetProtocolInfo", "", "Source Sink"},
		{"GetCurrentConnectionIDs", "", "ConnectionIDs"},
		{"GetCurrentConnectionInfo", "ConnectionID", "RcsID AVTransportID ProtocolInfo PeerConnectionManager PeerConnectionID Direction Status"},
	}},
}

const version = "<specVersion><major>1</major><minor>0</minor></specVersion>"
const rendererType = "urn:schemas-upnp-org:device:MediaRenderer:1"
const serverID = "Windows UPnP/1.0 QuickScreen/2"
const xmlDecl = `<?xml version="1.0" encoding="UTF-8"?>`

func (s service) urn() string  { return "urn:schemas-upnp-org:service:" + s.name + ":1" }
func (s service) path() string { return strings.ToLower(s.name) }
func (s service) scpd() string {
	var actions, states strings.Builder
	seen := map[string]bool{}
	for _, a := range s.actions {
		fmt.Fprintf(&actions, "<action><name>%s</name><argumentList>", a.name)
		for i, names := range []string{a.input, a.output} {
			for _, n := range strings.Fields(names) {
				fmt.Fprintf(&actions, `<argument><name>%s</name><direction>%s</direction><relatedStateVariable>%s</relatedStateVariable></argument>`, n, []string{"in", "out"}[i], n)
				if !seen[n] {
					seen[n] = true
					typ := "string"
					switch n {
					case "InstanceID", "NrTracks", "Track":
						typ = "ui4"
					case "CurrentVolume", "DesiredVolume":
						typ = "ui2"
					case "CurrentMute", "DesiredMute":
						typ = "boolean"
					case "RelCount", "AbsCount":
						typ = "i4"
					}
					fmt.Fprintf(&states, `<stateVariable sendEvents="no"><name>%s</name><dataType>%s</dataType></stateVariable>`, n, typ)
				}
			}
		}
		actions.WriteString("</argumentList></action>")
	}
	event := "LastChange"
	if s.name == "ConnectionManager" {
		event = "SinkProtocolInfo"
	}
	fmt.Fprintf(&states, `<stateVariable sendEvents="yes"><name>%s</name><dataType>string</dataType></stateVariable>`, event)
	return xmlDecl + `<scpd xmlns="urn:schemas-upnp-org:service-1-0">` + version + "<actionList>" + actions.String() + "</actionList><serviceStateTable>" + states.String() + "</serviceStateTable></scpd>"
}

func describe(name, id string) map[string]string {
	var list strings.Builder
	pages := map[string]string{}
	for _, s := range services {
		fmt.Fprintf(&list, `<service><serviceType>%s</serviceType><serviceId>urn:upnp-org:serviceId:%s</serviceId><SCPDURL>/dlna/scpd/%s.xml</SCPDURL><controlURL>/dlna/control/%s</controlURL><eventSubURL>/dlna/event/%s</eventSubURL></service>`, s.urn(), s.name, s.path(), s.path(), s.path())
		pages["/dlna/scpd/"+s.path()+".xml"] = s.scpd()
	}
	pages["/dlna/device.xml"] = xmlDecl + `<root xmlns="urn:schemas-upnp-org:device-1-0">` + version + "<device><deviceType>" + rendererType + "</deviceType><friendlyName>" + html.EscapeString(name) + "</friendlyName><manufacturer>QuickScreen</manufacturer><modelName>QuickScreen</modelName><UDN>" + id + "</UDN><serviceList>" + list.String() + "</serviceList></device></root>"
	return pages
}
