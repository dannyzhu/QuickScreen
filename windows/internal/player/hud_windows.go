package player

import (
	"fmt"
	"net"
	"net/netip"
	"unsafe"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/registry"
)

var kernel = windows.NewLazySystemDLL("kernel32.dll")
var psapi = windows.NewLazySystemDLL("psapi.dll")

func (s *systemSample) sample(host string) {
	v := windows.RtlGetVersion()
	name := ""
	if k, e := registry.OpenKey(registry.LOCAL_MACHINE, `HARDWARE\DESCRIPTION\System\CentralProcessor\0`, registry.QUERY_VALUE); e == nil {
		name, _, _ = k.GetStringValue("ProcessorNameString")
		k.Close()
	}
	s.lines = fmt.Sprintf("系统版本  Windows %d.%d · Build %d · %s", v.MajorVersion, v.MinorVersion, v.BuildNumber, name)
	var idle, k, u uint64
	var create, exit, pk, pu windows.Filetime
	if ok, _, _ := kernel.NewProc("GetSystemTimes").Call(uintptr(unsafe.Pointer(&idle)), uintptr(unsafe.Pointer(&k)), uintptr(unsafe.Pointer(&u))); ok != 0 && windows.GetProcessTimes(windows.CurrentProcess(), &create, &exit, &pk, &pu) == nil {
		total, active := k+u, k+u-idle
		proc := (uint64(pk.HighDateTime)<<32 | uint64(pk.LowDateTime)) + (uint64(pu.HighDateTime)<<32 | uint64(pu.LowDateTime))
		if total > s.cpu && s.cpu > 0 && active >= s.active && proc >= s.proc {
			s.lines += fmt.Sprintf("\nCPU信息  系统 %.1f%% · 应用 %.1f%%", 100*float64(active-s.active)/float64(total-s.cpu), 100*float64(proc-s.proc)/float64(total-s.cpu))
		}
		s.cpu, s.active, s.proc = total, active, proc
	}
	var mem struct {
		length, load     uint32
		total, available uint64
		other            [5]uint64
	}
	mem.length = uint32(unsafe.Sizeof(mem))
	var pm struct {
		length, faults uint32
		peak, working  uintptr
		other          [6]uintptr
	}
	pm.length = uint32(unsafe.Sizeof(pm))
	if ok, _, _ := kernel.NewProc("GlobalMemoryStatusEx").Call(uintptr(unsafe.Pointer(&mem))); ok != 0 {
		s.lines += fmt.Sprintf("\n内存信息  系统 %d / %d MB (%d%%) · 可用 %d MB", (mem.total-mem.available)>>20, mem.total>>20, mem.load, mem.available>>20)
		if ok, _, _ := psapi.NewProc("GetProcessMemoryInfo").Call(uintptr(windows.CurrentProcess()), uintptr(unsafe.Pointer(&pm)), uintptr(pm.length)); ok != 0 {
			s.lines += fmt.Sprintf(" · 应用 %d MB", pm.working>>20)
		}
	}
	all, _ := net.Interfaces()
	for _, nic := range all {
		addresses, _ := nic.Addrs()
		for _, addr := range addresses {
			a, e := netip.ParsePrefix(addr.String())
			if e != nil || a.Addr().String() != host {
				continue
			}
			row := windows.MibIfRow2{InterfaceIndex: uint32(nic.Index)}
			if windows.GetIfEntry2Ex(0, &row) == nil {
				kind := map[uint32]string{6: "以太网", 71: "Wi-Fi", 24: "回环"}[row.Type]
				if kind == "" {
					kind = "其他"
				}
				s.lines += fmt.Sprintf("\n网络接口  %s · 接收链路 %d Mbps", kind, row.ReceiveLinkSpeed/1000000)
			}
			return
		}
	}
}
