//go:build receiverprobe

// Command receiverprobe casts a five-second moving test pattern over Direct.
// Run go run -tags receiverprobe ./cmd/receiverprobe -ip 127.0.0.1 -port 9870
// on a Mac after mygo native check, or put the Windows exe beside Qsengine.dll.
package main

import (
	"flag"
	"fmt"
	"os"

	"quickscreen/internal/direct"
)

func main() {
	ip := flag.String("ip", "127.0.0.1", "receiver LAN IP")
	port := flag.Int("port", 9870, "receiver TCP port")
	flag.Parse()
	if *port < 1 || *port > 65535 || flag.NArg() != 0 {
		flag.Usage()
		os.Exit(2)
	}
	if err := direct.SendProbe(*ip, uint16(*port)); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	fmt.Println("Sent 150 silent H.264 test frames (1280x720, 30 fps).")
}
