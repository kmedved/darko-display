// darko-display (MIT).

package session

import (
	"encoding/json"
	"fmt"
	"net"
	"strings"
	"time"

	"github.com/pion/ice/v4"
	"github.com/pion/logging"
	"github.com/pion/stun/v4"
)

// Roles, matching DARKO_ICE_CONTROLLING and DARKO_ICE_CONTROLLED. The viewer (QUIC client) is
// controlling and dials; the host (QUIC server) is controlled and accepts.
const (
	RoleControlling uint32 = 1
	RoleControlled  uint32 = 2
)

// Flags, matching DARKO_ICE_FLAG_*.
const (
	FlagRelayOnly       uint32 = 1 // gather relay candidates only
	FlagLoopback        uint32 = 2 // also gather on lo0 / 127.0.0.1 / ::1 (tests)
	FlagNoIPv6          uint32 = 4 // IPv4 candidates and IPv4 TURN transports only
	FlagInsecureTURNTLS uint32 = 8 // tests only: skip turns:/DTLS certificate verification
)

// DefaultMaxPacket is used when Config.MaxPacket is zero.
const DefaultMaxPacket = 1200

const (
	checkInterval       = 200 * time.Millisecond
	keepaliveInterval   = 2 * time.Second
	disconnectedTimeout = 5 * time.Second
	failedTimeout       = 15 * time.Second
)

// How long the controlling agent holds a valid pair of each candidate type before nominating it
// (pion's *AcceptanceMinWait; a pair waits for the longer of its two candidates' waits). Pion
// nominates only the best valid pair, and host (0) < srflx < prflx < relay, so a direct pair beats
// a relay pair: it is nominated sooner, and a relay pair is held until direct checks have had
// 200 ms. Host and srflx checks finish in 5-60 ms, so a peer behind symmetric NAT or CGNAT still
// reaches the relay 800 ms sooner than with a one-second wait. Pion's own srflx (500 ms) and prflx
// (1 s) defaults would rank both direct types behind a 200 ms relay.
const (
	SrflxAcceptanceMinWait = 100 * time.Millisecond
	PrflxAcceptanceMinWait = 150 * time.Millisecond
	RelayAcceptanceMinWait = 200 * time.Millisecond
)

// Config is one agent's configuration (darko_ice_config_t).
type Config struct {
	// ICEServersJSON is the Worker's [{"urls":[...],"username":"...","credential":"..."}]. Empty
	// means no STUN/TURN servers (host candidates only).
	ICEServersJSON string
	Role           uint32 // RoleControlling or RoleControlled
	MaxPacket      int    // 0 means DefaultMaxPacket; at most RxSlotSize
	Flags          uint32
}

func (c Config) has(flag uint32) bool { return c.Flags&flag != 0 }

// AcceptanceMinWaits are the srflx, prflx and relay nomination waits the agent runs with. With
// FlagRelayOnly all three are 0: every local candidate is a relay, so there is nothing direct to
// wait for, and a remote srflx or prflx candidate must not hold the relay pair back.
func (c Config) AcceptanceMinWaits() (srflx, prflx, relay time.Duration) {
	if c.has(FlagRelayOnly) {
		return 0, 0, 0
	}
	return SrflxAcceptanceMinWait, PrflxAcceptanceMinWait, RelayAcceptanceMinWait
}

// ParseICEServers turns the Worker's RTCIceServer JSON into pion STUN/TURN URIs, with the username
// and credential set on every turn:/turns: URI. URLs that don't parse are skipped, so a future
// scheme the Worker passes through can't break the session. Malformed JSON is an error.
func ParseICEServers(raw string) ([]*stun.URI, error) {
	if raw == "" {
		return nil, nil
	}
	var servers []struct {
		URLs                 []string
		Username, Credential string
	}
	if err := json.Unmarshal([]byte(raw), &servers); err != nil {
		return nil, fmt.Errorf("ice_servers_json: %w", err)
	}

	var uris []*stun.URI
	for _, server := range servers {
		for _, text := range server.URLs {
			uri, err := stun.ParseURI(text)
			if err != nil {
				continue
			}
			if uri.Scheme == stun.SchemeTypeTURN || uri.Scheme == stun.SchemeTypeTURNS {
				uri.Username = server.Username
				uri.Password = server.Credential
			}
			uris = append(uris, uri)
		}
	}
	return uris, nil
}

// droppedInterfacePrefixes never carry a usable ICE path: VPN tunnels (utun, ipsec), Apple
// peer-to-peer and low-latency links (awdl, llw), the Apple network-processor interface (anpi),
// the access-point interface (ap), and legacy tunnels (gif, stf).
var droppedInterfacePrefixes = []string{"utun", "ipsec", "awdl", "llw", "anpi", "ap", "gif", "stf"}

// allowedInterfacePrefixes carry real paths: Wi-Fi and Ethernet (en), cellular (pdp_ip), and a
// Mac's link aggregates (bond, 802.3ad on a Mac Studio or Mac Pro) and VLAN interfaces (vlan).
var allowedInterfacePrefixes = []string{"en", "pdp_ip", "bond", "vlan"}

// InterfaceAllowed is the agent's interface filter: allowedInterfacePrefixes, plus Internet
// Sharing's bridge100 on a Mac. Loopback (lo*) only with FlagLoopback.
func InterfaceAllowed(name string, loopback bool) bool {
	if strings.HasPrefix(name, "lo") {
		return loopback
	}
	for _, prefix := range droppedInterfacePrefixes {
		if strings.HasPrefix(name, prefix) {
			return false
		}
	}
	for _, prefix := range allowedInterfacePrefixes {
		if strings.HasPrefix(name, prefix) {
			return true
		}
	}
	return name == "bridge100"
}

// IPAllowed is the agent's local address filter: no link-local addresses (169.254/16,
// fe80::/10), loopback only with FlagLoopback, and no IPv6 with FlagNoIPv6.
func IPAllowed(ip net.IP, loopback, noIPv6 bool) bool {
	switch {
	case ip.IsLoopback():
		return loopback && (ip.To4() != nil || !noIPv6)
	case ip.IsLinkLocalUnicast():
		return false
	case ip.To4() == nil:
		return !noIPv6
	default:
		return true
	}
}

// agentOptions builds the pion options for cfg.
func agentOptions(cfg Config, urls []*stun.URI) []ice.AgentOption {
	loopback, noIPv6 := cfg.has(FlagLoopback), cfg.has(FlagNoIPv6)

	networkTypes := []ice.NetworkType{ice.NetworkTypeUDP4, ice.NetworkTypeUDP6}
	turnTransports := []ice.NetworkType{
		ice.NetworkTypeUDP4, ice.NetworkTypeUDP6, ice.NetworkTypeTCP4, ice.NetworkTypeTCP6,
	}
	if noIPv6 {
		networkTypes = []ice.NetworkType{ice.NetworkTypeUDP4}
		turnTransports = []ice.NetworkType{ice.NetworkTypeUDP4, ice.NetworkTypeTCP4}
	}

	// Error level by default; PION_LOG_DEBUG=all (and friends) still turn on pion's own logging.
	loggerFactory := logging.NewDefaultLoggerFactory()
	srflxWait, prflxWait, relayWait := cfg.AcceptanceMinWaits()

	opts := []ice.AgentOption{
		ice.WithLoggerFactory(loggerFactory),
		ice.WithUrls(urls),
		ice.WithNetworkTypes(networkTypes),
		ice.WithTURNTransportProtocols(turnTransports),
		// QueryOnly (pion's default) opens a 5353 multicast socket, which iOS refuses without the
		// managed multicast entitlement. Host candidates carry plain IPs instead.
		ice.WithMulticastDNSMode(ice.MulticastDNSModeDisabled),
		ice.WithInterfaceFilter(func(name string) bool { return InterfaceAllowed(name, loopback) }),
		ice.WithIPFilter(func(ip net.IP) bool { return IPAllowed(ip, loopback, noIPv6) }),
		ice.WithCheckInterval(checkInterval),
		ice.WithKeepaliveInterval(keepaliveInterval),
		ice.WithDisconnectedTimeout(disconnectedTimeout),
		ice.WithFailedTimeout(failedTimeout),
		ice.WithSrflxAcceptanceMinWait(srflxWait),
		ice.WithPrflxAcceptanceMinWait(prflxWait),
		ice.WithRelayAcceptanceMinWait(relayWait),
	}
	if loopback {
		opts = append(opts, ice.WithIncludeLoopback())
	}
	if cfg.has(FlagRelayOnly) {
		opts = append(opts, ice.WithCandidateTypes([]ice.CandidateType{ice.CandidateTypeRelay}))
	}
	if cfg.has(FlagInsecureTURNTLS) {
		opts = append(opts, ice.WithInsecureSkipVerify(true))
	}
	return opts
}
