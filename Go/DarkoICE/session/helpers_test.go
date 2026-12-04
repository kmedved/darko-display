// darko-display (MIT).

package session

import (
	"encoding/binary"
	"fmt"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// recorder implements Callbacks for tests: it trickles candidates straight to its peer, records
// states and paths, and turns OnReadable into a channel wake-up.
type recorder struct {
	name string
	peer atomic.Pointer[Session]

	readable chan struct{}
	changed  chan struct{} // a state or path was recorded (see waitFor)

	mu        sync.Mutex
	states    []State
	path      Path
	havePath  bool
	paths     int // OnSelectedPath calls so far
	connected chan struct{}
	failed    chan struct{}
	pathCh    chan struct{}
	once      struct{ connected, failed, path sync.Once }
}

func newRecorder(name string) *recorder {
	return &recorder{
		name:      name,
		readable:  make(chan struct{}, 1),
		changed:   make(chan struct{}, 1),
		connected: make(chan struct{}),
		failed:    make(chan struct{}),
		pathCh:    make(chan struct{}),
	}
}

func (r *recorder) OnLocalCandidate(candidate string) {
	if peer := r.peer.Load(); peer != nil {
		_ = peer.AddRemoteCandidate(candidate) // never blocks: pion adds it on its own goroutine
	}
}

func (r *recorder) OnState(state State) {
	r.mu.Lock()
	r.states = append(r.states, state)
	r.mu.Unlock()
	r.signal()
	switch state {
	case StateConnected, StateCompleted:
		r.once.connected.Do(func() { close(r.connected) })
	case StateFailed:
		r.once.failed.Do(func() { close(r.failed) })
	default:
	}
}

func (r *recorder) OnSelectedPath(path Path) {
	r.mu.Lock()
	r.path, r.havePath = path, true
	r.paths++
	r.mu.Unlock()
	r.signal()
	r.once.path.Do(func() { close(r.pathCh) })
}

func (r *recorder) signal() {
	select {
	case r.changed <- struct{}{}:
	default:
	}
}

// waitFor waits until cond holds, re-checking it whenever a state or path is recorded.
func (r *recorder) waitFor(t *testing.T, timeout time.Duration, what string, cond func() bool) {
	t.Helper()
	deadline := time.After(timeout)
	for !cond() {
		select {
		case <-r.changed:
		case <-deadline:
			t.Fatalf("%s: no %s after %v (states %v)", r.name, what, timeout, r.statesSnapshot())
		}
	}
}

func (r *recorder) pathCount() int {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.paths
}

func (r *recorder) OnReadable() {
	select {
	case r.readable <- struct{}{}:
	default:
	}
}

func (r *recorder) selectedPath() (Path, bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.path, r.havePath
}

// pair is a connected viewer (controlling) and host (controlled).
type pair struct {
	viewer, host   *Session
	rViewer, rHost *recorder
}

func (p *pair) close() {
	var wg sync.WaitGroup
	for _, s := range []*Session{p.viewer, p.host} {
		wg.Add(1)
		go func() {
			defer wg.Done()
			s.Close()
		}()
	}
	wg.Wait()
}

// newPair creates both agents, wires trickle signaling between them and starts gathering and
// checks. It does not wait for the connection.
func newPair(t *testing.T, viewerCfg, hostCfg Config) *pair {
	t.Helper()
	viewerCfg.Role, hostCfg.Role = RoleControlling, RoleControlled
	p := &pair{rViewer: newRecorder("viewer"), rHost: newRecorder("host")}
	var err error
	if p.viewer, err = New(viewerCfg, p.rViewer); err != nil {
		t.Fatalf("viewer New: %v", err)
	}
	if p.host, err = New(hostCfg, p.rHost); err != nil {
		p.viewer.Close()
		t.Fatalf("host New: %v", err)
	}
	t.Cleanup(p.close)
	p.rViewer.peer.Store(p.host)
	p.rHost.peer.Store(p.viewer)

	vu, vp, err := p.viewer.LocalCredentials()
	if err != nil {
		t.Fatalf("viewer credentials: %v", err)
	}
	hu, hp, err := p.host.LocalCredentials()
	if err != nil {
		t.Fatalf("host credentials: %v", err)
	}
	if err := p.viewer.Gather(); err != nil {
		t.Fatalf("viewer Gather: %v", err)
	}
	if err := p.host.Gather(); err != nil {
		t.Fatalf("host Gather: %v", err)
	}
	if err := p.host.Connect(vu, vp); err != nil {
		t.Fatalf("host Connect: %v", err)
	}
	if err := p.viewer.Connect(hu, hp); err != nil {
		t.Fatalf("viewer Connect: %v", err)
	}
	return p
}

// waitConnected waits until both sides report CONNECTED and a selected path.
func (p *pair) waitConnected(t *testing.T, timeout time.Duration) (viewer, host Path) {
	t.Helper()
	deadline := time.After(timeout)
	for _, r := range []*recorder{p.rViewer, p.rHost} {
		for _, ch := range []chan struct{}{r.connected, r.pathCh} {
			select {
			case <-ch:
			case <-r.failed:
				t.Fatalf("%s: ICE failed (states %v)", r.name, r.statesSnapshot())
			case <-deadline:
				t.Fatalf("%s: not connected after %v (states %v)", r.name, timeout, r.statesSnapshot())
			}
		}
	}
	viewer, _ = p.rViewer.selectedPath()
	host, _ = p.rHost.selectedPath()
	return viewer, host
}

func (r *recorder) statesSnapshot() []State {
	r.mu.Lock()
	defer r.mu.Unlock()
	return append([]State(nil), r.states...)
}

// datagram builds packet seq: a big-endian sequence number, then a pattern derived from it.
func datagram(buf []byte, seq uint32) []byte {
	binary.BigEndian.PutUint32(buf, seq)
	for i := 4; i < len(buf); i++ {
		buf[i] = byte(seq*131 + uint32(i)*7) //nolint:gosec // test pattern
	}
	return buf
}

func checkDatagram(pkt []byte, size int) (uint32, error) {
	if len(pkt) != size {
		return 0, fmt.Errorf("length %d, want %d", len(pkt), size)
	}
	seq := binary.BigEndian.Uint32(pkt)
	for i := 4; i < len(pkt); i++ {
		if pkt[i] != byte(seq*131+uint32(i)*7) { //nolint:gosec // test pattern
			return seq, fmt.Errorf("seq %d: byte %d corrupted", seq, i)
		}
	}
	return seq, nil
}

// transferResult is what one direction of a transfer delivered.
type transferResult struct {
	received, dupes, corrupt int
	firstErr                 error
}

// transfer sends count datagrams of size bytes from src to dst and verifies each one on arrival.
// A window of in-flight datagrams keeps the sockets from overflowing and, being at most TxSlots,
// keeps the transmit ring from evicting, so loss is not expected on loopback; a stalled window
// gives up after stall and moves on (lossy UDP relays).
func transfer(t *testing.T, src, dst *Session, dstRec *recorder, count, size, window int, stall time.Duration) transferResult {
	t.Helper()
	if window > TxSlots {
		t.Fatalf("transfer window %d exceeds TxSlots (%d): the transmit ring would drop its oldest", window, TxSlots)
	}
	var (
		res      transferResult
		received atomic.Int64
		seen     = make([]bool, count)
		recvDone = make(chan struct{})
		stopRecv = make(chan struct{})
		buf      = make([]byte, 64*RxSlotSize)
		lens     = make([]uint16, 64)
	)
	go func() {
		defer close(recvDone)
		for {
			for {
				n := dst.RecvBatch(buf, lens)
				if n == 0 {
					break
				}
				off := 0
				for i := range n {
					pkt := buf[off : off+int(lens[i])]
					off += int(lens[i])
					seq, err := checkDatagram(pkt, size)
					switch {
					case err != nil:
						res.corrupt++
						if res.firstErr == nil {
							res.firstErr = err
						}
					case int(seq) >= count:
						res.corrupt++
					case seen[seq]:
						res.dupes++
					default:
						seen[seq] = true
						res.received++
						received.Add(1)
					}
				}
			}
			if received.Load() == int64(count) {
				return
			}
			select {
			case <-dstRec.readable:
			case <-stopRecv:
				return
			}
		}
	}()

	pkt := make([]byte, size)
	for seq := range count {
		waitStart := time.Now()
		for int64(seq)-received.Load() >= int64(window) && time.Since(waitStart) < stall {
			time.Sleep(50 * time.Microsecond)
		}
		if rc := src.Send(datagram(pkt, uint32(seq))); rc != SendOK { //nolint:gosec // seq < count
			t.Fatalf("Send(seq %d) = %d", seq, rc)
		}
	}

	select {
	case <-recvDone:
	case <-time.After(10 * time.Second):
		close(stopRecv)
		<-recvDone
	}
	return res
}

// queuedTx copies the datagrams waiting in the transmit ring, oldest first.
func (s *Session) queuedTx() [][]byte {
	s.txMu.Lock()
	defer s.txMu.Unlock()
	out := make([][]byte, 0, s.txCount)
	for i := range s.txCount {
		slot := (s.txHead + i) % TxSlots
		base := slot * s.maxPacket
		out = append(out, append([]byte(nil), s.txBuf[base:base+int(s.txLens[slot])]...))
	}
	return out
}
