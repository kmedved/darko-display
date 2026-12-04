// darko-display (MIT).

// Command capi is DarkoICE's C ABI (include/darko_ice.h), built with -buildmode=c-archive by
// scripts/build-ice.sh. Handles are runtime/cgo.Handle values that wrap a *session.Session.
package main

/*
#cgo CFLAGS: -I${SRCDIR}/../include
// cgo writes its own prototypes for the exported functions (without const), so the header's are
// hidden here. Swift and C callers see the header's const-correct prototypes; the ABI is the same.
#define DARKO_ICE_NO_PROTOTYPES 1
#include <stdlib.h>
#include <string.h>
#include "darko_ice.h"

static inline void darko_ice_call_local_candidate(darko_ice_callbacks_t cb, const char *cand, size_t len) {
	if (cb.on_local_candidate) cb.on_local_candidate(cb.ctx, cand, len);
}
static inline void darko_ice_call_state(darko_ice_callbacks_t cb, uint32_t state) {
	if (cb.on_state) cb.on_state(cb.ctx, state);
}
static inline void darko_ice_call_selected_path(darko_ice_callbacks_t cb, const darko_ice_path_t *path) {
	if (cb.on_selected_path) cb.on_selected_path(cb.ctx, path);
}
static inline void darko_ice_call_readable(darko_ice_callbacks_t cb) {
	if (cb.on_readable) cb.on_readable(cb.ctx);
}
*/
import "C"

import (
	"runtime"
	"runtime/cgo"
	"time"
	"unsafe"

	"github.com/kmedved/darko-display/Go/DarkoICE/session"
)

// Version is DarkoICE's own version; darko_ice_version adds pion's and Go's.
const Version = "1.0.0"

var versionString = C.CString("DarkoICE " + Version + " (pion/ice " + session.PionICEVersion + "; " +
	runtime.Version() + ")")

func main() {}

// cCallbacks forwards session events to the caller's C function pointers. The struct holds only
// C pointers, so passing it (and &path) to C follows the cgo pointer rules.
type cCallbacks struct{ cb C.darko_ice_callbacks_t }

func (c *cCallbacks) OnLocalCandidate(candidate string) {
	cs := C.CString(candidate) // NUL-terminated copy; "" for end of gathering
	defer C.free(unsafe.Pointer(cs))
	C.darko_ice_call_local_candidate(c.cb, cs, C.size_t(len(candidate)))
}

func (c *cCallbacks) OnState(state session.State) {
	C.darko_ice_call_state(c.cb, C.uint32_t(state))
}

func (c *cCallbacks) OnSelectedPath(path session.Path) {
	var p C.darko_ice_path_t
	fillPath(&p, path)
	C.darko_ice_call_selected_path(c.cb, &p)
}

func (c *cCallbacks) OnReadable() {
	C.darko_ice_call_readable(c.cb)
}

func fillPath(out *C.darko_ice_path_t, path session.Path) {
	out.route = C.uint32_t(path.Route)
	out.relay_protocol = C.uint32_t(path.RelayProtocol)
	out.local_is_ipv6 = 0
	if path.LocalIsIPv6 {
		out.local_is_ipv6 = 1
	}
	out.rtt_us = C.uint64_t(path.RTT / time.Microsecond)
	copyCString(out.local_addr[:], path.LocalAddr)
	copyCString(out.remote_addr[:], path.RemoteAddr)
}

// copyCString writes s into dst, truncated and always NUL-terminated (when dst is non-empty).
func copyCString(dst []C.char, s string) {
	if len(dst) == 0 {
		return
	}
	n := min(len(s), len(dst)-1)
	for i := range n {
		dst[i] = C.char(s[i])
	}
	dst[n] = 0
}

func writeCString(dst *C.char, capacity C.size_t, s string) bool {
	if dst == nil || capacity == 0 {
		return false
	}
	buf := unsafe.Slice(dst, int(capacity))
	copyCString(buf, s)
	return len(s) < int(capacity)
}

// lookup resolves a handle; stale, deleted and unknown handles give nil instead of a panic.
func lookup(h C.darko_ice_t) (s *session.Session) {
	if h == 0 {
		return nil
	}
	defer func() {
		if recover() != nil {
			s = nil
		}
	}()
	s, _ = cgo.Handle(h).Value().(*session.Session)
	return s
}

func deleteHandle(h C.darko_ice_t) {
	defer func() { _ = recover() }() // already deleted by a concurrent close
	cgo.Handle(h).Delete()
}

func goString(p *C.char) string {
	if p == nil {
		return ""
	}
	return C.GoString(p)
}

//export darko_ice_new
func darko_ice_new(cfg *C.darko_ice_config_t, cb C.darko_ice_callbacks_t, errBuf *C.char, errCap C.size_t) (h C.darko_ice_t) {
	fail := func(msg string) C.darko_ice_t {
		writeCString(errBuf, errCap, msg)
		return 0
	}
	defer func() {
		if r := recover(); r != nil {
			h = fail("darko_ice_new: internal error")
		}
	}()
	if cfg == nil {
		return fail("darko_ice_new: cfg is NULL")
	}
	s, err := session.New(session.Config{
		ICEServersJSON:      goString(cfg.ice_servers_json),
		Role:                uint32(cfg.role),
		MaxPacket:           int(cfg.max_packet),
		Flags:               uint32(cfg.flags),
		CheckInterval:       time.Duration(cfg.check_interval_ms) * time.Millisecond,
		DisconnectedTimeout: time.Duration(cfg.disconnected_timeout_ms) * time.Millisecond,
		FailedTimeout:       time.Duration(cfg.failed_timeout_ms) * time.Millisecond,
		KeepaliveInterval:   time.Duration(cfg.keepalive_ms) * time.Millisecond,
	}, &cCallbacks{cb: cb})
	if err != nil {
		return fail(err.Error())
	}
	writeCString(errBuf, errCap, "")
	return C.darko_ice_t(cgo.NewHandle(s))
}

//export darko_ice_local_credentials
func darko_ice_local_credentials(h C.darko_ice_t, ufrag *C.char, ucap C.size_t, pwd *C.char, pcap C.size_t) C.int {
	s := lookup(h)
	if s == nil {
		return -1
	}
	u, p, err := s.LocalCredentials()
	if err != nil {
		return -1
	}
	okU := writeCString(ufrag, ucap, u)
	okP := writeCString(pwd, pcap, p)
	if !okU || !okP {
		return -1
	}
	return 0
}

//export darko_ice_gather
func darko_ice_gather(h C.darko_ice_t) C.int {
	s := lookup(h)
	if s == nil || s.Gather() != nil {
		return -1
	}
	return 0
}

//export darko_ice_add_remote_candidate
func darko_ice_add_remote_candidate(h C.darko_ice_t, cand *C.char, n C.size_t) C.int {
	s := lookup(h)
	if s == nil {
		return -1
	}
	text := ""
	if cand != nil && n > 0 {
		text = C.GoStringN(cand, C.int(n))
	}
	if s.AddRemoteCandidate(text) != nil {
		return -1
	}
	return 0
}

//export darko_ice_connect
func darko_ice_connect(h C.darko_ice_t, remoteUfrag, remotePwd *C.char) C.int {
	s := lookup(h)
	if s == nil || s.Connect(goString(remoteUfrag), goString(remotePwd)) != nil {
		return -1
	}
	return 0
}

//export darko_ice_recv_batch
func darko_ice_recv_batch(h C.darko_ice_t, buf *C.uint8_t, capacity C.size_t, lens *C.uint16_t, maxPkts C.size_t) C.size_t {
	s := lookup(h)
	if s == nil || buf == nil || lens == nil || capacity == 0 || maxPkts == 0 {
		return 0
	}
	data := unsafe.Slice((*byte)(unsafe.Pointer(buf)), int(capacity))
	sizes := unsafe.Slice((*uint16)(unsafe.Pointer(lens)), int(maxPkts))
	return C.size_t(s.RecvBatch(data, sizes))
}

//export darko_ice_send
func darko_ice_send(h C.darko_ice_t, pkt *C.uint8_t, n C.size_t) C.int {
	s := lookup(h)
	if s == nil {
		return session.SendClosed
	}
	if pkt == nil || n == 0 || n > C.size_t(s.MaxPacket()) {
		return session.SendBadLength
	}
	return C.int(s.Send(unsafe.Slice((*byte)(unsafe.Pointer(pkt)), int(n))))
}

//export darko_ice_selected_path
func darko_ice_selected_path(h C.darko_ice_t, out *C.darko_ice_path_t) C.int {
	s := lookup(h)
	if s == nil || out == nil {
		return -1
	}
	path, ok := s.SelectedPath()
	if !ok {
		return -1
	}
	fillPath(out, path)
	return 0
}

//export darko_ice_restart
func darko_ice_restart(h C.darko_ice_t, iceServersJSON *C.char) C.int {
	s := lookup(h)
	if s == nil || s.Restart(goString(iceServersJSON)) != nil {
		return -1
	}
	return 0
}

//export darko_ice_close
func darko_ice_close(h C.darko_ice_t) {
	s := lookup(h)
	if s == nil {
		return
	}
	s.Close() // waits for in-flight callbacks; concurrent closes all wait for completion
	deleteHandle(h)
}

//export darko_ice_version
func darko_ice_version() *C.char {
	return versionString
}
