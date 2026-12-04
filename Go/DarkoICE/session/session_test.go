// darko-display (MIT).

package session

import (
	"errors"
	"math/rand/v2"
	"net"
	"reflect"
	"runtime/debug"
	"slices"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/pion/stun/v4"

	"github.com/kmedved/darko-display/Go/DarkoICE/internal/localturn"
)

// TestLoopbackHostToViewer: two in-process agents on host candidates; 10,000 1200-byte datagrams
// from the host to the viewer arrive intact, each exactly once, over a host route.
func TestLoopbackHostToViewer(t *testing.T) {
	cfg := Config{Flags: FlagLoopback}
	p := newPair(t, cfg, cfg)
	viewerPath, hostPath := p.waitConnected(t, 20*time.Second)

	for side, path := range map[string]Path{"viewer": viewerPath, "host": hostPath} {
		if path.Route != RouteHost || path.RelayProtocol != RelayNone {
			t.Fatalf("%s path = %+v, want a host route with no relay", side, path)
		}
		if path.LocalAddr == "" || path.RemoteAddr == "" {
			t.Fatalf("%s path has no addresses: %+v", side, path)
		}
	}
	if got, ok := p.viewer.SelectedPath(); !ok || got.Route != RouteHost {
		t.Fatalf("viewer SelectedPath() = %+v, %v", got, ok)
	}

	const count, size = 10_000, 1200
	start := time.Now()
	res := transfer(t, p.host, p.viewer, p.rViewer, count, size, TxSlots, 5*time.Second)
	elapsed := time.Since(start)
	if res.firstErr != nil || res.corrupt != 0 || res.dupes != 0 {
		t.Fatalf("integrity: corrupt %d, dupes %d, first error %v", res.corrupt, res.dupes, res.firstErr)
	}
	if res.received != count {
		rxDrop, txDrop := p.viewer.Dropped()
		t.Fatalf("received %d of %d (viewer rx drops %d, tx drops %d)", res.received, count, rxDrop, txDrop)
	}
	t.Logf("host -> viewer: %d x %d B in %v (%.1f Mbit/s), path %s -> %s",
		count, size, elapsed.Round(time.Millisecond),
		float64(count*size*8)/elapsed.Seconds()/1e6, hostPath.LocalAddr, hostPath.RemoteAddr)

	// The reverse direction works too (QUIC needs both).
	back := transfer(t, p.viewer, p.host, p.rHost, 500, size, 128, 5*time.Second)
	if back.received != 500 || back.corrupt != 0 || back.dupes != 0 {
		t.Fatalf("viewer -> host: %+v", back)
	}
}

func TestLocalTURNUDP(t *testing.T) { testLocalTURN(t, "udp", RelayUDP) }
func TestLocalTURNTCP(t *testing.T) { testLocalTURN(t, "tcp", RelayTCP) }
func TestLocalTURNTLS(t *testing.T) { testLocalTURN(t, "tls", RelayTLS) }

// testLocalTURN: both agents relay-only through an in-process pion/turn server over one transport.
// They connect over a relay route that reports the transport, and datagrams flow both ways.
func testLocalTURN(t *testing.T, transport string, want RelayProtocol) {
	server, err := localturn.Start(localturn.Options{})
	if err != nil {
		t.Fatalf("local TURN server: %v", err)
	}
	defer func() { _ = server.Close() }()
	servers, err := server.ICEServersJSON(transport)
	if err != nil {
		t.Fatal(err)
	}

	cfg := Config{
		ICEServersJSON: servers,
		Flags:          FlagRelayOnly | FlagLoopback | FlagNoIPv6 | FlagInsecureTURNTLS,
	}
	p := newPair(t, cfg, cfg)
	defer p.close() // before the TURN server closes
	viewerPath, hostPath := p.waitConnected(t, 30*time.Second)

	for side, path := range map[string]Path{"viewer": viewerPath, "host": hostPath} {
		if path.Route != RouteRelay {
			t.Fatalf("%s route = %d, want RouteRelay (%+v)", side, path.Route, path)
		}
		if path.RelayProtocol != want {
			t.Fatalf("%s relay protocol = %d, want %d (%+v)", side, path.RelayProtocol, want, path)
		}
	}
	if got, ok := p.host.SelectedPath(); !ok || got.RelayProtocol != want {
		t.Fatalf("host SelectedPath() = %+v, %v", got, ok)
	}

	const count, size = 1000, 1200
	minimum := count // TCP and TLS are reliable end to end on loopback
	if transport == "udp" {
		minimum = count * 99 / 100
	}
	for _, dir := range []struct {
		name     string
		src, dst *Session
		dstRec   *recorder
	}{
		{"host -> viewer", p.host, p.viewer, p.rViewer},
		{"viewer -> host", p.viewer, p.host, p.rHost},
	} {
		res := transfer(t, dir.src, dir.dst, dir.dstRec, count, size, 64, 2*time.Second)
		if res.firstErr != nil || res.corrupt != 0 || res.dupes != 0 {
			t.Fatalf("%s integrity: corrupt %d, dupes %d, first error %v", dir.name, res.corrupt, res.dupes, res.firstErr)
		}
		if res.received < minimum {
			t.Fatalf("%s: received %d of %d (want >= %d)", dir.name, res.received, count, minimum)
		}
		t.Logf("%s over TURN/%s: %d of %d delivered", dir.name, transport, res.received, count)
	}
}

// TestMaxPacketEnforced: Send rejects datagrams over max_packet (-2) and accepts max_packet; a full
// transmit ring still queues (0), dropping its oldest datagram; a closed session refuses (-3).
func TestMaxPacketEnforced(t *testing.T) {
	s, err := New(Config{Role: RoleControlling, Flags: FlagLoopback}, newRecorder("solo"))
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()

	if s.MaxPacket() != 1200 {
		t.Fatalf("default MaxPacket = %d, want 1200", s.MaxPacket())
	}
	if rc := s.Send(make([]byte, 1201)); rc != SendBadLength {
		t.Fatalf("Send(1201 B) = %d, want %d", rc, SendBadLength)
	}
	if rc := s.Send(nil); rc != SendBadLength {
		t.Fatalf("Send(0 B) = %d, want %d", rc, SendBadLength)
	}
	if rc := s.Send(make([]byte, 1200)); rc != SendOK {
		t.Fatalf("Send(1200 B) = %d, want %d", rc, SendOK)
	}

	// Not connected, so no writer drains the ring: it fills, then drops its head for each new one.
	for i := 1; i < TxSlots; i++ {
		if rc := s.Send(make([]byte, 1200)); rc != SendOK {
			t.Fatalf("Send #%d = %d, want %d", i+1, rc, SendOK)
		}
	}
	if _, tx := s.Dropped(); tx != 0 {
		t.Fatalf("tx drops with the ring just full = %d, want 0", tx)
	}
	if rc := s.Send(make([]byte, 100)); rc != SendOK {
		t.Fatalf("Send into a full ring = %d, want %d (queued, oldest dropped)", rc, SendOK)
	}
	if _, tx := s.Dropped(); tx != 1 {
		t.Fatalf("tx drops = %d, want 1", tx)
	}
	if q := s.queuedTx(); len(q) != TxSlots || len(q[TxSlots-1]) != 100 {
		t.Fatalf("ring holds %d datagrams, newest %d B; want %d, newest 100 B", len(q), len(q[len(q)-1]), TxSlots)
	}

	s.Close()
	if rc := s.Send(make([]byte, 1200)); rc != SendClosed {
		t.Fatalf("Send after Close = %d, want %d", rc, SendClosed)
	}

	big, err := New(Config{Role: RoleControlled, MaxPacket: 1232}, newRecorder("big"))
	if err != nil {
		t.Fatal(err)
	}
	defer big.Close()
	if rc := big.Send(make([]byte, 1232)); rc != SendOK {
		t.Fatalf("Send(1232 B) with max_packet 1232 = %d", rc)
	}
	if rc := big.Send(make([]byte, 1233)); rc != SendBadLength {
		t.Fatalf("Send(1233 B) with max_packet 1232 = %d", rc)
	}

	for _, bad := range []Config{
		{Role: 0},
		{Role: 3},
		{Role: RoleControlling, MaxPacket: RxSlotSize + 1},
		{Role: RoleControlling, ICEServersJSON: "{not json"},
	} {
		if s, err := New(bad, newRecorder("bad")); err == nil {
			s.Close()
			t.Fatalf("New(%+v) succeeded, want an error", bad)
		}
	}
}

// TestTxRingDropsOldest: the transmit ring holds TxSlots (128) datagrams and, when full, evicts the
// oldest so the newest (QUIC's latest ACK, PING or input) always gets in. Unit level first (no
// writer runs before Connect), then a flood over a connected pair while the writer drains it,
// which must deliver only intact datagrams, including the newest.
func TestTxRingDropsOldest(t *testing.T) {
	if TxSlots != 128 {
		t.Fatalf("TxSlots = %d, want 128 (the queueing bound darko_ice.h documents)", TxSlots)
	}
	s, err := New(Config{Role: RoleControlling, Flags: FlagLoopback}, newRecorder("solo"))
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()

	const size = 64
	pkt := make([]byte, size)
	send := func(from, to int) {
		t.Helper()
		for seq := from; seq < to; seq++ {
			if rc := s.Send(datagram(pkt, uint32(seq))); rc != SendOK { //nolint:gosec // seq < 1000
				t.Fatalf("Send(#%d) = %d, want %d", seq, rc, SendOK)
			}
		}
	}
	// queuedFrom checks that the ring holds exactly #first ... #first+TxSlots-1, oldest first.
	queuedFrom := func(first int) {
		t.Helper()
		queued := s.queuedTx()
		if len(queued) != TxSlots {
			t.Fatalf("ring holds %d datagrams, want %d", len(queued), TxSlots)
		}
		for i, q := range queued {
			seq, err := checkDatagram(q, size)
			if err != nil || int(seq) != first+i {
				t.Fatalf("ring[%d] = #%d (%v), want #%d", i, seq, err, first+i)
			}
		}
	}

	// #0 ... #128: the 129th evicts #0 and #128 (the newest) is queued at the tail.
	send(0, TxSlots+1)
	if _, tx := s.Dropped(); tx != 1 {
		t.Fatalf("tx drops after %d sends = %d, want 1", TxSlots+1, tx)
	}
	queuedFrom(1)

	// Keep going well past a full lap: still the newest TxSlots, in order, one drop per extra send.
	const total = 3*TxSlots + 7
	send(TxSlots+1, total)
	if _, tx := s.Dropped(); tx != total-TxSlots {
		t.Fatalf("tx drops after %d sends = %d, want %d", total, tx, total-TxSlots)
	}
	queuedFrom(total - TxSlots)

	// A flood far faster than the writer can send: eviction races the writer's dequeue (under -race,
	// the writer copies its datagram out under the lock, so eviction never tears one), and every
	// datagram that arrives is intact and unique. The last one sent is never evicted.
	cfg := Config{Flags: FlagLoopback | FlagNoIPv6}
	p := newPair(t, cfg, cfg)
	p.waitConnected(t, 20*time.Second)

	const flood, big = 4000, 1200
	payload := make([]byte, big)
	for seq := range flood {
		if rc := p.host.Send(datagram(payload, uint32(seq))); rc != SendOK { //nolint:gosec // seq < flood
			t.Fatalf("flood Send(#%d) = %d", seq, rc)
		}
	}
	_, evicted := p.host.Dropped()
	if evicted == 0 {
		t.Fatalf("a %d-datagram flood evicted nothing: the drop-head path never ran against the writer", flood)
	}

	var received, corrupt, dupes int
	seen := make([]bool, flood)
	buf, lens := make([]byte, 64*RxSlotSize), make([]uint16, 64)
	deadline := time.Now().Add(10 * time.Second)
	for !seen[flood-1] && time.Now().Before(deadline) {
		n := p.viewer.RecvBatch(buf, lens)
		if n == 0 {
			select {
			case <-p.rViewer.readable:
			case <-time.After(20 * time.Millisecond):
			}
			continue
		}
		off := 0
		for i := range n {
			seq, err := checkDatagram(buf[off:off+int(lens[i])], big)
			off += int(lens[i])
			switch {
			case err != nil || int(seq) >= flood:
				corrupt++
			case seen[seq]:
				dupes++
			default:
				seen[seq] = true
				received++
			}
		}
	}
	if corrupt != 0 || dupes != 0 {
		t.Fatalf("flood: %d corrupt, %d duplicate datagrams", corrupt, dupes)
	}
	if !seen[flood-1] {
		t.Fatalf("flood: the newest datagram (#%d) never arrived (%d received, %d evicted)", flood-1, received, evicted)
	}
	t.Logf("flood of %d: %d evicted at the head, %d delivered intact including the newest", flood, evicted, received)
}

// TestAcceptanceMinWaits: host (0) <= srflx <= prflx <= relay on every agent, so a direct pair is
// never ranked behind a relay pair: 100/150/200 ms normally, all 0 on relay-only agents. Read back
// from the pion agent a Session runs, so neither our options nor a pion default (srflx 500 ms,
// prflx 1 s, relay 2 s) can quietly come back.
func TestAcceptanceMinWaits(t *testing.T) {
	direct := [3]time.Duration{100 * time.Millisecond, 150 * time.Millisecond, 200 * time.Millisecond}
	for _, tc := range []struct {
		flags uint32
		want  [3]time.Duration // srflx, prflx, relay
	}{
		{0, direct},
		{FlagLoopback | FlagNoIPv6, direct},
		{FlagRelayOnly, [3]time.Duration{}},
		{FlagRelayOnly | FlagLoopback | FlagNoIPv6 | FlagInsecureTURNTLS, [3]time.Duration{}},
	} {
		for _, role := range []uint32{RoleControlling, RoleControlled} {
			cfg := Config{Role: role, Flags: tc.flags}
			if s, p, r := cfg.AcceptanceMinWaits(); [3]time.Duration{s, p, r} != tc.want {
				t.Errorf("flags %#x: Config.AcceptanceMinWaits() = %v/%v/%v, want %v", tc.flags, s, p, r, tc.want)
			}
			s, err := New(cfg, newRecorder("wait"))
			if err != nil {
				t.Fatalf("flags %#x role %d: %v", tc.flags, role, err)
			}
			agent := reflect.ValueOf(s.agent).Elem()
			var got [4]time.Duration // host, srflx, prflx, relay
			for i, name := range []string{
				"hostAcceptanceMinWait", "srflxAcceptanceMinWait", "prflxAcceptanceMinWait", "relayAcceptanceMinWait",
			} {
				field := agent.FieldByName(name)
				if !field.IsValid() {
					s.Close()
					t.Fatalf("pion/ice %s has no Agent.%s", PionICEVersion, name)
				}
				got[i] = time.Duration(field.Int())
			}
			s.Close()
			host, srflx, prflx, relay := got[0], got[1], got[2], got[3]
			if [3]time.Duration{srflx, prflx, relay} != tc.want {
				t.Errorf("flags %#x role %d: agent srflx/prflx/relay waits = %v/%v/%v, want %v",
					tc.flags, role, srflx, prflx, relay, tc.want)
			}
			if !(host == 0 && host <= srflx && srflx <= prflx && prflx <= relay) {
				t.Errorf("flags %#x role %d: agent waits host %v, srflx %v, prflx %v, relay %v are not 0 <= srflx <= prflx <= relay",
					tc.flags, role, host, srflx, prflx, relay)
			}
		}
	}
}

// TestSessionRestart: an ICE restart in place on a connected loopback pair. Both agents get new
// credentials, drop back to CHECKING, reconnect on the peer's new credentials and select a path
// again, and the same rings, reader and writer then carry datagrams both ways. A bad server list
// is refused without disturbing the session, and a closed session refuses to restart.
func TestSessionRestart(t *testing.T) {
	cfg := Config{Flags: FlagLoopback | FlagNoIPv6}
	p := newPair(t, cfg, cfg)
	p.waitConnected(t, 20*time.Second)
	if res := transfer(t, p.host, p.viewer, p.rViewer, 200, 1200, 64, 5*time.Second); res.received != 200 ||
		res.corrupt != 0 || res.dupes != 0 {
		t.Fatalf("before restart, host -> viewer: %+v", res)
	}

	type side struct {
		s                *Session
		r                *recorder
		ufrag, pwd       string
		stateMark, paths int
	}
	sides := []*side{{s: p.viewer, r: p.rViewer}, {s: p.host, r: p.rHost}}
	for _, sd := range sides {
		var err error
		if sd.ufrag, sd.pwd, err = sd.s.LocalCredentials(); err != nil {
			t.Fatalf("%s credentials: %v", sd.r.name, err)
		}
		sd.stateMark, sd.paths = len(sd.r.statesSnapshot()), sd.r.pathCount()
	}

	// Restart both before either gathers, so no new candidate reaches a peer still on the old
	// generation (its restart would discard it).
	for _, sd := range sides {
		if err := sd.s.Restart(""); err != nil {
			t.Fatalf("%s Restart: %v", sd.r.name, err)
		}
	}
	creds := make([][2]string, len(sides))
	for i, sd := range sides {
		ufrag, pwd, err := sd.s.LocalCredentials()
		if err != nil {
			t.Fatalf("%s credentials after restart: %v", sd.r.name, err)
		}
		if ufrag == sd.ufrag || pwd == sd.pwd {
			t.Fatalf("%s credentials unchanged by restart (ufrag %q)", sd.r.name, ufrag)
		}
		creds[i] = [2]string{ufrag, pwd}
	}
	for _, sd := range sides {
		if err := sd.s.Gather(); err != nil {
			t.Fatalf("%s Gather after restart: %v", sd.r.name, err)
		}
	}
	if err := p.host.Connect(creds[0][0], creds[0][1]); err != nil {
		t.Fatalf("host Connect after restart: %v", err)
	}
	if err := p.viewer.Connect(creds[1][0], creds[1][1]); err != nil {
		t.Fatalf("viewer Connect after restart: %v", err)
	}

	for _, sd := range sides {
		sd.r.waitFor(t, 20*time.Second, "CHECKING then CONNECTED after restart", func() bool {
			states := sd.r.statesSnapshot()[sd.stateMark:]
			i := slices.Index(states, StateChecking)
			return i >= 0 && slices.ContainsFunc(states[i+1:], func(s State) bool {
				return s == StateConnected || s == StateCompleted
			})
		})
		sd.r.waitFor(t, 20*time.Second, "new selected path after restart", func() bool {
			return sd.r.pathCount() > sd.paths
		})
		if path, ok := sd.s.SelectedPath(); !ok || path.Route != RouteHost {
			t.Fatalf("%s SelectedPath() after restart = %+v, %v; want a host route", sd.r.name, path, ok)
		}
		if bad := slices.Index(sd.r.statesSnapshot()[sd.stateMark:], StateFailed); bad >= 0 {
			t.Fatalf("%s failed during restart (states %v)", sd.r.name, sd.r.statesSnapshot())
		}
	}

	for _, dir := range []struct {
		name     string
		src, dst *Session
		dstRec   *recorder
	}{
		{"host -> viewer", p.host, p.viewer, p.rViewer},
		{"viewer -> host", p.viewer, p.host, p.rHost},
	} {
		res := transfer(t, dir.src, dir.dst, dir.dstRec, 1000, 1200, 64, 5*time.Second)
		if res.received != 1000 || res.corrupt != 0 || res.dupes != 0 || res.firstErr != nil {
			t.Fatalf("after restart, %s: %+v", dir.name, res)
		}
	}

	// A malformed server list is refused before anything changes.
	if err := p.viewer.Restart("{not json"); err == nil {
		t.Fatal("Restart with malformed ice_servers_json succeeded, want an error")
	}
	if ufrag, _, _ := p.viewer.LocalCredentials(); ufrag != creds[0][0] {
		t.Fatalf("a refused Restart changed the viewer's ufrag to %q", ufrag)
	}

	p.close()
	if err := p.viewer.Restart(""); !errors.Is(err, ErrClosed) {
		t.Fatalf("Restart after Close = %v, want ErrClosed", err)
	}
}

// closeProbe implements Callbacks and counts any callback that is running, or starts, after Close
// returned. Callbacks sometimes sleep, so some are in flight while Close runs.
type closeProbe struct {
	peer       atomic.Pointer[Session]
	returned   atomic.Bool
	calls      atomic.Int64
	violations atomic.Int64
	readable   chan struct{}
}

func (c *closeProbe) callback(work func()) {
	if c.returned.Load() {
		c.violations.Add(1)
	}
	c.calls.Add(1)
	if rand.IntN(4) == 0 {
		time.Sleep(time.Duration(rand.IntN(300)) * time.Microsecond)
	}
	if work != nil {
		work()
	}
	if c.returned.Load() {
		c.violations.Add(1)
	}
}

func (c *closeProbe) OnLocalCandidate(candidate string) {
	c.callback(func() {
		if peer := c.peer.Load(); peer != nil {
			_ = peer.AddRemoteCandidate(candidate)
		}
	})
}
func (c *closeProbe) OnState(State)       { c.callback(nil) }
func (c *closeProbe) OnSelectedPath(Path) { c.callback(nil) }
func (c *closeProbe) OnReadable() {
	c.callback(func() {
		select {
		case c.readable <- struct{}{}:
		default:
		}
	})
}

// TestCloseNoCallbacksAfterReturn closes agent pairs at random moments (gathering, checking,
// connected with traffic flowing both ways), from two goroutines at once, and asserts that no
// callback ever runs after Close returned.
func TestCloseNoCallbacksAfterReturn(t *testing.T) {
	const iterations = 24
	var totalCalls int64
	for i := range iterations {
		phase := i % 3
		probes := [2]*closeProbe{{readable: make(chan struct{}, 1)}, {readable: make(chan struct{}, 1)}}
		var sessions [2]*Session
		for k, role := range []uint32{RoleControlling, RoleControlled} {
			s, err := New(Config{Role: role, Flags: FlagLoopback | FlagNoIPv6}, probes[k])
			if err != nil {
				t.Fatal(err)
			}
			sessions[k] = s
		}
		probes[0].peer.Store(sessions[1])
		probes[1].peer.Store(sessions[0])

		u0, p0, _ := sessions[0].LocalCredentials()
		u1, p1, _ := sessions[1].LocalCredentials()
		for _, s := range sessions {
			if err := s.Gather(); err != nil {
				t.Fatal(err)
			}
		}

		stop := make(chan struct{})
		var traffic sync.WaitGroup
		if phase >= 1 {
			_ = sessions[0].Connect(u1, p1)
			_ = sessions[1].Connect(u0, p0)
		}
		if phase == 2 {
			// Wait (bounded) for the connection, then keep both directions busy.
			deadline := time.Now().Add(10 * time.Second)
			for time.Now().Before(deadline) {
				if _, ok := sessions[0].SelectedPath(); ok {
					break
				}
				time.Sleep(5 * time.Millisecond)
			}
			for k := range sessions {
				traffic.Add(2)
				go func() { // sender
					defer traffic.Done()
					pkt := make([]byte, 1200)
					for {
						select {
						case <-stop:
							return
						default:
						}
						if sessions[k].Send(pkt) == SendClosed {
							return
						}
						time.Sleep(20 * time.Microsecond)
					}
				}()
				go func() { // drainer
					defer traffic.Done()
					buf, lens := make([]byte, 16*RxSlotSize), make([]uint16, 16)
					for {
						for sessions[k].RecvBatch(buf, lens) > 0 {
						}
						select {
						case <-probes[k].readable:
						case <-stop:
							return
						case <-time.After(10 * time.Millisecond):
						}
					}
				}()
			}
		}
		time.Sleep(time.Duration(rand.IntN(40)) * time.Millisecond)

		// Close both sessions, each from two goroutines at once.
		var closers sync.WaitGroup
		for k := range sessions {
			for range 2 {
				closers.Add(1)
				go func() {
					defer closers.Done()
					start := time.Now()
					sessions[k].Close()
					probes[k].returned.Store(true)
					if d := time.Since(start); d > 5*time.Second {
						t.Errorf("iteration %d: Close took %v", i, d)
					}
				}()
			}
		}
		closers.Wait()
		close(stop)
		traffic.Wait()
		time.Sleep(50 * time.Millisecond) // give stragglers a chance to (wrongly) call back

		for k, probe := range probes {
			if v := probe.violations.Load(); v != 0 {
				t.Fatalf("iteration %d (phase %d), session %d: %d callbacks after Close returned", i, phase, k, v)
			}
			totalCalls += probe.calls.Load()
		}
	}
	t.Logf("%d iterations, %d callbacks, none after Close returned", iterations, totalCalls)
}

func TestParseICEServers(t *testing.T) {
	const worker = `[{"urls":["stun:stun.example.net:3478","turn:turn.example.net:3478?transport=udp",
		"turn:turn.example.net:3478?transport=tcp","turns:turn.example.net:443?transport=tcp","bogus::"],
		"username":"u1","credential":"c1"}]`
	uris, err := ParseICEServers(worker)
	if err != nil {
		t.Fatal(err)
	}
	if len(uris) != 4 {
		t.Fatalf("got %d URIs, want 4 (the bogus one skipped): %v", len(uris), uris)
	}
	if uris[0].Scheme != stun.SchemeTypeSTUN || uris[0].Username != "" {
		t.Fatalf("STUN URI = %+v, want no credentials", uris[0])
	}
	for _, uri := range uris[1:] {
		if uri.Username != "u1" || uri.Password != "c1" {
			t.Fatalf("TURN URI %v lacks credentials", uri)
		}
	}
	if uris[3].Scheme != stun.SchemeTypeTURNS || uris[3].Proto != stun.ProtoTypeTCP || uris[3].Port != 443 {
		t.Fatalf("turns URI = %+v", uris[3])
	}

	for _, ok := range []string{
		``, `null`, `[]`,
		`{"iceServers":[{"urls":"turn:a.example:3478","username":"u","credential":"c"}]}`,
		`{"iceServers":{"urls":["turn:a.example:3478"],"username":"u","credential":"c"}}`,
		`{"urls":"stun:a.example:3478"}`,
		`[{"url":"stun:a.example:3478"}]`,
	} {
		if _, err := ParseICEServers(ok); err != nil {
			t.Fatalf("ParseICEServers(%q): %v", ok, err)
		}
	}
	for _, bad := range []string{`{`, `"turn:a"`, `[{"urls":42}]`, `{"iceServers":"x"}`} {
		if _, err := ParseICEServers(bad); err == nil {
			t.Fatalf("ParseICEServers(%q) succeeded, want an error", bad)
		}
	}
}

func TestInterfaceAndIPFilters(t *testing.T) {
	for _, tc := range []struct {
		name     string
		loopback bool
		want     bool
	}{
		{"en0", false, true}, {"en1", false, true}, {"pdp_ip0", false, true}, {"bridge100", false, true},
		{"bond0", false, true}, {"bond1", false, true}, {"vlan0", false, true}, {"vlan10", false, true},
		{"lo0", false, false}, {"lo0", true, true},
		{"utun3", false, false}, {"ipsec0", false, false}, {"awdl0", false, false}, {"llw0", false, false},
		{"anpi0", false, false}, {"ap1", false, false}, {"gif0", false, false}, {"stf0", false, false},
		{"bridge0", false, false}, {"utun0", true, false},
	} {
		if got := InterfaceAllowed(tc.name, tc.loopback); got != tc.want {
			t.Errorf("InterfaceAllowed(%q, loopback %v) = %v, want %v", tc.name, tc.loopback, got, tc.want)
		}
	}
	for _, tc := range []struct {
		ip               string
		loopback, noIPv6 bool
		want             bool
	}{
		{"192.168.1.20", false, false, true},
		{"10.0.0.2", false, true, true},
		{"169.254.10.1", false, false, false},
		{"fe80::1", false, false, false},
		{"2001:db8::1", false, false, true},
		{"2001:db8::1", false, true, false},
		{"127.0.0.1", false, false, false},
		{"127.0.0.1", true, false, true},
		{"::1", true, false, true},
		{"::1", true, true, false},
	} {
		if got := IPAllowed(net.ParseIP(tc.ip), tc.loopback, tc.noIPv6); got != tc.want {
			t.Errorf("IPAllowed(%s, loopback %v, noIPv6 %v) = %v, want %v", tc.ip, tc.loopback, tc.noIPv6, got, tc.want)
		}
	}
}

func TestPionVersionPinned(t *testing.T) {
	info, ok := debug.ReadBuildInfo()
	if !ok {
		t.Skip("no build info")
	}
	for _, dep := range info.Deps {
		if dep.Path == "github.com/pion/ice/v4" {
			if dep.Version != PionICEVersion {
				t.Fatalf("pion/ice is %s, PionICEVersion says %s", dep.Version, PionICEVersion)
			}
			return
		}
	}
	t.Fatal("github.com/pion/ice/v4 not in the build info")
}
