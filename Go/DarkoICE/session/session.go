// darko-display (MIT).

// Package session wraps one pion/ice agent as a connected datagram path for QUIC.
//
// The hot path never blocks the caller:
//   - Receive: a reader goroutine moves datagrams from the ICE connection into a preallocated ring
//     (RxSlots x RxSlotSize). Callbacks.OnReadable fires only when the ring goes from empty to
//     non-empty. RecvBatch clears that edge under the same lock when it returns 0.
//   - Send: Send copies the datagram into a bounded ring and a writer goroutine drains it, so
//     TURN-over-TCP/TLS backpressure stalls the writer, never QUIC's serial queue. A full ring drops
//     its oldest datagram (drop-head): the newest (QUIC's latest ACK, PING or input) always gets in,
//     and TxSlots bounds the queueing delay.
//
// Close guarantees that no callback runs after it returns.
package session

import (
	"errors"
	"fmt"
	"io"
	"net"
	"strconv"
	"sync"
	"sync/atomic"

	"github.com/pion/ice/v4"
)

// Ring geometry.
const (
	RxSlots    = 1024
	RxSlotSize = 1500 // largest datagram received; anything larger is dropped
	// TxSlots bounds the transmit queue: 128 x 1200 B is about 154 KB, or 0.6 s at 2 Mbit/s over
	// turns:443?transport=tcp (512 slots queued 2.5 s of stale datagrams there).
	TxSlots = 128
)

// Send results, matching darko_ice_send.
const (
	SendOK        = 0
	SendBadLength = -2 // zero length or longer than MaxPacket
	SendClosed    = -3
)

// State mirrors DARKO_ICE_NEW ... DARKO_ICE_CLOSED.
type State uint32

const (
	StateNew State = iota
	StateChecking
	StateConnected
	StateCompleted
	StateDisconnected
	StateFailed
	StateClosed
)

// RelayProtocol mirrors DARKO_ICE_RELAY_*.
type RelayProtocol uint32

const (
	RelayNone RelayProtocol = iota
	RelayUDP
	RelayTCP
	RelayTLS
	RelayDTLS
)

// Path describes the selected candidate pair (darko_ice_path_t).
type Path struct {
	Relayed       bool // either end is a relay candidate
	RelayProtocol RelayProtocol
	RemoteAddr    string
}

// Callbacks receives a session's events. Methods run on Go-owned goroutines, possibly
// concurrently with each other, and must not block. None may call Close on its own session.
type Callbacks interface {
	// OnLocalCandidate delivers a local candidate to trickle; "" means gathering is done.
	OnLocalCandidate(candidate string)
	OnState(state State)
	OnSelectedPath(path Path)
	// OnReadable: the receive ring went empty -> non-empty. Drain with RecvBatch until it returns 0.
	OnReadable()
}

// ErrClosed is returned by calls on a closed session.
var ErrClosed = errors.New("darko_ice: session closed")

// Session is one ICE agent and its datagram path.
type Session struct {
	agent     *ice.Agent
	cb        Callbacks
	role      uint32
	maxPacket int

	closed atomic.Bool // set first thing in Close: Send and the API calls refuse after it

	// The callback gate: a callback runs only after enter() succeeds and Close waits for every
	// one in flight, so none runs after Close returns.
	cbMu     sync.Mutex
	cbClosed bool
	cbWG     sync.WaitGroup

	closeMu  sync.Mutex // held for the whole of Close, so a concurrent Close also waits
	finished bool

	connMu     sync.Mutex
	connecting bool
	ioClosed   bool
	ioWG       sync.WaitGroup
	done       chan struct{}

	// Receive ring. The reader goroutine owns slot (rxHead+rxCount) % RxSlots while it reads into
	// it; RecvBatch only reads published slots, [rxHead, rxHead+rxCount).
	rxMu       sync.Mutex
	rxBuf      []byte
	rxScratch  []byte
	rxLens     [RxSlots]uint16
	rxHead     int
	rxCount    int
	rxNotified bool

	// Transmit ring, [txHead, txHead+txCount). Send fills slot (txHead+txCount) % TxSlots, first
	// evicting the head when the ring is full. The writer copies the head into txOut and frees its
	// slot under txMu, so no slot is ever read outside the lock and eviction is always safe.
	txMu    sync.Mutex
	txBuf   []byte
	txLens  [TxSlots]uint16
	txHead  int
	txCount int
	txOut   []byte // the writer's own copy of the datagram it is sending
	txWake  chan struct{}
}

// New creates an agent. No callback runs before New returns.
func New(cfg Config, cb Callbacks) (*Session, error) {
	maxPacket := cfg.MaxPacket
	if maxPacket == 0 {
		maxPacket = DefaultMaxPacket
	}
	urls, err := ParseICEServers(cfg.ICEServersJSON)
	if err != nil {
		return nil, err
	}
	agent, err := ice.NewAgentWithOptions(agentOptions(cfg, urls)...)
	if err != nil {
		return nil, fmt.Errorf("darko_ice: %w", err)
	}

	s := &Session{
		agent:     agent,
		cb:        cb,
		role:      cfg.Role,
		maxPacket: maxPacket,
		done:      make(chan struct{}),
		rxBuf:     make([]byte, RxSlots*RxSlotSize),
		rxScratch: make([]byte, RxSlotSize),
		txBuf:     make([]byte, TxSlots*maxPacket),
		txOut:     make([]byte, maxPacket),
		txWake:    make(chan struct{}, 1),
	}
	// Handlers are in place before any gathering or checking can start, so no event is lost.
	_ = agent.OnCandidate(s.handleCandidate)
	_ = agent.OnConnectionStateChange(s.handleState)
	_ = agent.OnSelectedCandidatePairChange(s.handleSelectedPair)
	return s, nil
}

// MaxPacket is the largest datagram Send accepts.
func (s *Session) MaxPacket() int { return s.maxPacket }

// LocalCredentials returns this agent's ICE ufrag and password.
func (s *Session) LocalCredentials() (ufrag, pwd string, err error) {
	if s.closed.Load() {
		return "", "", ErrClosed
	}
	return s.agent.GetLocalUserCredentials()
}

// Gather starts candidate gathering; candidates arrive through OnLocalCandidate.
func (s *Session) Gather() error {
	if s.closed.Load() {
		return ErrClosed
	}
	return s.agent.GatherCandidates()
}

// AddRemoteCandidate adds one trickled remote candidate. "" (end of candidates) is a no-op.
func (s *Session) AddRemoteCandidate(candidate string) error {
	if s.closed.Load() {
		return ErrClosed
	}
	if candidate == "" {
		return nil
	}
	c, err := ice.UnmarshalCandidate(candidate)
	if err != nil {
		return err
	}
	return s.agent.AddRemoteCandidate(c)
}

// Connect starts connectivity checks and returns at once: Dial when controlling, Accept when
// controlled. Once only.
func (s *Session) Connect(remoteUfrag, remotePwd string) error {
	s.connMu.Lock()
	defer s.connMu.Unlock()
	if s.ioClosed || s.closed.Load() {
		return ErrClosed
	}
	if s.connecting {
		return errors.New("darko_ice: already connecting")
	}

	var (
		conn *ice.Conn
		err  error
	)
	if s.role == RoleControlling {
		conn, err = s.agent.StartDial(remoteUfrag, remotePwd)
	} else {
		conn, err = s.agent.StartAccept(remoteUfrag, remotePwd)
	}
	if err != nil {
		return err
	}
	s.connecting = true
	s.ioWG.Add(2)
	go s.readLoop(conn)
	go s.writeLoop(conn)
	return nil
}

// Send queues one datagram for the writer goroutine and returns SendOK. It never blocks. When the
// ring is full it evicts the oldest queued datagram to make room.
func (s *Session) Send(pkt []byte) int {
	n := len(pkt)
	if n == 0 || n > s.maxPacket {
		return SendBadLength
	}
	if s.closed.Load() {
		return SendClosed
	}
	s.txMu.Lock()
	if s.txCount == TxSlots {
		s.txHead = (s.txHead + 1) % TxSlots
		s.txCount--
	}
	slot := (s.txHead + s.txCount) % TxSlots
	copy(s.txBuf[slot*s.maxPacket:], pkt)
	s.txLens[slot] = uint16(n) //nolint:gosec // n <= maxPacket <= RxSlotSize
	s.txCount++
	wake := s.txCount == 1
	s.txMu.Unlock()
	if wake {
		select {
		case s.txWake <- struct{}{}:
		default:
		}
	}
	return SendOK
}

// RecvBatch moves up to len(lens) received datagrams into buf, packed back to back, and returns
// how many it moved. A datagram that can never fit in buf is dropped. Returning 0 means the ring
// is empty and re-arms OnReadable.
func (s *Session) RecvBatch(buf []byte, lens []uint16) int {
	s.rxMu.Lock()
	defer s.rxMu.Unlock()
	off, k := 0, 0
	for k < len(lens) && s.rxCount > 0 {
		n := int(s.rxLens[s.rxHead])
		if off+n > len(buf) && k > 0 {
			break
		}
		if off+n <= len(buf) { // else larger than the caller's whole buffer: dropped
			base := s.rxHead * RxSlotSize
			copy(buf[off:off+n], s.rxBuf[base:base+n])
			lens[k] = uint16(n) //nolint:gosec // n <= RxSlotSize
			off += n
			k++
		}
		s.rxHead = (s.rxHead + 1) % RxSlots
		s.rxCount--
	}
	if k == 0 {
		s.rxNotified = false
	}
	return k
}

// SelectedPath returns the selected candidate pair, if any.
func (s *Session) SelectedPath() (Path, bool) {
	if s.closed.Load() {
		return Path{}, false
	}
	pair, err := s.agent.GetSelectedCandidatePair()
	if err != nil || pair == nil {
		return Path{}, false
	}
	return describe(pair.Local, pair.Remote), true
}

// Close closes the agent and its sockets. It is idempotent and safe to call concurrently: every
// caller returns only once the session is fully closed. No callback runs after Close returns.
func (s *Session) Close() {
	s.closeMu.Lock()
	defer s.closeMu.Unlock()
	if s.finished {
		return
	}
	s.closed.Store(true)

	s.cbMu.Lock()
	s.cbClosed = true
	s.cbMu.Unlock()
	s.cbWG.Wait() // every callback that got past the gate has returned; no new one can start

	_ = s.agent.GracefulClose() // pion's notifiers now hit the closed gate and return at once

	s.connMu.Lock()
	s.ioClosed = true // Connect can no longer start the reader and writer
	s.connMu.Unlock()
	close(s.done)
	s.ioWG.Wait() // the closed agent fails Read and Write, and done stops an idle writer

	s.finished = true
}

// enter admits one callback unless the session is closing.
func (s *Session) enter() bool {
	s.cbMu.Lock()
	defer s.cbMu.Unlock()
	if s.cbClosed {
		return false
	}
	s.cbWG.Add(1)
	return true
}

func (s *Session) leave() { s.cbWG.Done() }

func (s *Session) handleCandidate(c ice.Candidate) {
	text := ""
	if c != nil {
		text = c.Marshal()
	}
	if !s.enter() {
		return
	}
	defer s.leave()
	s.cb.OnLocalCandidate(text)
}

func (s *Session) handleState(state ice.ConnectionState) {
	mapped, ok := mapState(state)
	if !ok || !s.enter() {
		return
	}
	defer s.leave()
	s.cb.OnState(mapped)
}

func (s *Session) handleSelectedPair(local, remote ice.Candidate) {
	if !s.enter() {
		return
	}
	defer s.leave()
	s.cb.OnSelectedPath(describe(local, remote))
}

func (s *Session) fireReadable() {
	if !s.enter() {
		return
	}
	defer s.leave()
	s.cb.OnReadable()
}

func (s *Session) readLoop(conn *ice.Conn) {
	defer s.ioWG.Done()
	for {
		s.rxMu.Lock()
		full := s.rxCount == RxSlots
		slot := (s.rxHead + s.rxCount) % RxSlots
		s.rxMu.Unlock()

		dst := s.rxScratch
		if !full {
			dst = s.rxBuf[slot*RxSlotSize : (slot+1)*RxSlotSize]
		}
		n, err := conn.Read(dst)
		if err != nil {
			if errors.Is(err, io.ErrShortBuffer) { // larger than RxSlotSize: consumed and dropped
				continue
			}
			return // the agent is closed
		}
		if n == 0 {
			continue
		}

		fire := false
		s.rxMu.Lock()
		if full {
			if s.rxCount == RxSlots {
				s.rxMu.Unlock()
				continue
			}
			slot = (s.rxHead + s.rxCount) % RxSlots
			copy(s.rxBuf[slot*RxSlotSize:], s.rxScratch[:n])
		}
		s.rxLens[slot] = uint16(n) //nolint:gosec // n <= RxSlotSize
		s.rxCount++
		if !s.rxNotified {
			s.rxNotified = true
			fire = true
		}
		s.rxMu.Unlock()
		if fire {
			s.fireReadable()
		}
	}
}

func (s *Session) writeLoop(conn *ice.Conn) {
	defer s.ioWG.Done()
	for {
		s.txMu.Lock()
		for s.txCount == 0 {
			s.txMu.Unlock()
			select {
			case <-s.txWake:
			case <-s.done:
				return
			}
			s.txMu.Lock()
		}
		n, base := int(s.txLens[s.txHead]), s.txHead*s.maxPacket
		copy(s.txOut, s.txBuf[base:base+n])
		s.txHead = (s.txHead + 1) % TxSlots
		s.txCount--
		s.txMu.Unlock()

		// Errors (no selected pair yet, closed) drop the datagram; QUIC recovers.
		_, _ = conn.Write(s.txOut[:n])

		select {
		case <-s.done:
			return
		default:
		}
	}
}

// describe maps a candidate pair to a Path.
func describe(local, remote ice.Candidate) Path {
	return Path{
		Relayed:       local.Type() == ice.CandidateTypeRelay || remote.Type() == ice.CandidateTypeRelay,
		RelayProtocol: relayProtocolOf(local),
		RemoteAddr:    net.JoinHostPort(remote.Address(), strconv.Itoa(remote.Port())),
	}
}

func relayProtocolOf(local ice.Candidate) RelayProtocol {
	relay, ok := local.(*ice.CandidateRelay)
	if !ok {
		return RelayNone
	}
	switch relay.RelayProtocol() {
	case "udp":
		return RelayUDP
	case "tcp":
		return RelayTCP
	case "tls":
		return RelayTLS
	case "dtls":
		return RelayDTLS
	default:
		return RelayNone
	}
}

func mapState(state ice.ConnectionState) (State, bool) {
	switch state {
	case ice.ConnectionStateNew:
		return StateNew, true
	case ice.ConnectionStateChecking:
		return StateChecking, true
	case ice.ConnectionStateConnected:
		return StateConnected, true
	case ice.ConnectionStateCompleted:
		return StateCompleted, true
	case ice.ConnectionStateDisconnected:
		return StateDisconnected, true
	case ice.ConnectionStateFailed:
		return StateFailed, true
	case ice.ConnectionStateClosed:
		return StateClosed, true
	default:
		return 0, false
	}
}
