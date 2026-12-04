// darko-display (MIT).

// Command turnd is a local pion/turn server for tests: TURN over UDP, TCP and TLS (self-signed) on
// 127.0.0.1. It prints one JSON line to stdout once it is listening, then serves until SIGINT or
// SIGTERM (or, with -exit-on-stdin-eof, until stdin closes, so it dies with a parent process):
//
//	{"host":"127.0.0.1","udp":53001,"tcp":53002,"tls":53003,"username":"darko",
//	 "credential":"darko-test-credential","realm":"darko.test","cert":"/tmp/.../cert.pem",
//	 "key":"/tmp/.../key.pem","ice_servers":{"udp":"[...]","tcp":"[...]","tls":"[...]"}}
//
// Each ice_servers value is a ready-made darko_ice_config_t.ice_servers_json. The TLS listener's
// certificate is self-signed, so an agent using "tls" needs DARKO_ICE_FLAG_INSECURE_TURN_TLS.
package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"os"
	"os/signal"
	"syscall"

	"github.com/kmedved/darko-display/Go/DarkoICE/internal/localturn"
)

func main() {
	var opts localturn.Options
	flag.StringVar(&opts.Username, "user", "", `TURN username (default "darko")`)
	flag.StringVar(&opts.Password, "pass", "", `TURN credential (default "darko-test-credential")`)
	flag.StringVar(&opts.Realm, "realm", "", `TURN realm (default "darko.test")`)
	flag.IntVar(&opts.UDPPort, "udp", 0, "UDP port (0 = ephemeral)")
	flag.IntVar(&opts.TCPPort, "tcp", 0, "TCP port (0 = ephemeral)")
	flag.IntVar(&opts.TLSPort, "tls", 0, "TLS port (0 = ephemeral)")
	flag.StringVar(&opts.CertDir, "cert-dir", "", "where to write cert.pem and key.pem (default: a temporary directory, removed on exit)")
	exitOnEOF := flag.Bool("exit-on-stdin-eof", false, "also exit when stdin reaches EOF")
	flag.Parse()

	server, err := localturn.Start(opts)
	if err != nil {
		fmt.Fprintln(os.Stderr, "turnd:", err)
		os.Exit(1)
	}

	iceServers := map[string]string{}
	for _, transport := range []string{"udp", "tcp", "tls"} {
		if iceServers[transport], err = server.ICEServersJSON(transport); err != nil {
			fmt.Fprintln(os.Stderr, "turnd:", err)
			_ = server.Close()
			os.Exit(1)
		}
	}
	line, err := json.Marshal(struct {
		*localturn.Server
		ICEServers map[string]string `json:"ice_servers"`
	}{server, iceServers})
	if err != nil {
		fmt.Fprintln(os.Stderr, "turnd:", err)
		_ = server.Close()
		os.Exit(1)
	}
	fmt.Println(string(line)) // stdout is unbuffered: the parent sees the line at once

	stop := make(chan os.Signal, 1)
	signal.Notify(stop, syscall.SIGINT, syscall.SIGTERM)
	stdinEOF := make(chan struct{})
	if *exitOnEOF {
		go func() {
			_, _ = io.Copy(io.Discard, os.Stdin)
			close(stdinEOF)
		}()
	}
	select {
	case <-stop:
	case <-stdinEOF:
	}
	if err := server.Close(); err != nil {
		fmt.Fprintln(os.Stderr, "turnd:", err)
		os.Exit(1)
	}
}
