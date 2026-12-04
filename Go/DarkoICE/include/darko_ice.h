/*
 * darko_ice.h: the C ABI of DarkoICE, a Pion ICE v4.4.10 agent built as a Go c-archive
 * (Packages/DarkoRelay/Binaries/DarkoICE.xcframework, scripts/build-ice.sh).
 *
 * This is the only header the xcframework ships. Go's generated _cgo_export.h is not shipped.
 *
 * One handle is one ICE agent plus one connected datagram path (QUIC runs on top of it). The
 * viewer is CONTROLLING (QUIC client), the host is CONTROLLED (QUIC server).
 *
 * Threading:
 *   - Every function may be called from any thread. Calls on one handle may overlap.
 *   - Callbacks run on Go-owned threads, possibly concurrently with each other and with any
 *     call. They must not block. Hop to your own queue and return.
 *   - A callback must never call darko_ice_close on its own handle, because close waits for
 *     in-flight callbacks.
 *   - No callback runs after darko_ice_close returns. Release `ctx` only after that.
 *
 * darko-display (MIT).
 */

#ifndef DARKO_ICE_H
#define DARKO_ICE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* An opaque agent handle (a runtime/cgo.Handle). 0 is never a valid handle. Stale and unknown
 * handles are tolerated: every call on them fails cleanly (or returns 0 bytes). */
typedef uint64_t darko_ice_t;

/* darko_ice_config_t.role */
enum { DARKO_ICE_CONTROLLING = 1, DARKO_ICE_CONTROLLED = 2 };

/* on_state(state) */
enum {
  DARKO_ICE_NEW,
  DARKO_ICE_CHECKING,
  DARKO_ICE_CONNECTED,
  DARKO_ICE_COMPLETED,
  DARKO_ICE_DISCONNECTED,
  DARKO_ICE_FAILED,
  DARKO_ICE_CLOSED
};

/* darko_ice_path_t.route: RELAY if either end of the selected pair is a relay candidate. Otherwise
 * the local candidate's type, except that a local host candidate paired with a remote srflx or
 * prflx candidate reports the remote type (the peer is behind a NAT). */
enum {
  DARKO_ICE_ROUTE_UNKNOWN,
  DARKO_ICE_ROUTE_HOST,
  DARKO_ICE_ROUTE_SRFLX,
  DARKO_ICE_ROUTE_PRFLX,
  DARKO_ICE_ROUTE_RELAY
};

/* darko_ice_path_t.relay_protocol: the transport from this agent to its TURN server when the
 * local candidate is a relay. NONE otherwise, including when only the peer is relayed. */
enum {
  DARKO_ICE_RELAY_NONE,
  DARKO_ICE_RELAY_UDP,
  DARKO_ICE_RELAY_TCP,
  DARKO_ICE_RELAY_TLS,
  DARKO_ICE_RELAY_DTLS
};

/* darko_ice_config_t.flags */
enum {
  /* Gather relay candidates only (forced-TURN mode and the relay tests). */
  DARKO_ICE_FLAG_RELAY_ONLY = 1,
  /* Also gather on lo0 and 127.0.0.1/::1 (tests). */
  DARKO_ICE_FLAG_LOOPBACK = 2,
  /* IPv4 only: no IPv6 candidates and no TURN over IPv6. */
  DARKO_ICE_FLAG_NO_IPV6 = 4,
  /* TESTS ONLY: skip certificate verification for turns: (TLS) and DTLS TURN servers, so tests can
   * use Go/DarkoICE/cmd/turnd's self-signed certificate. Never set in shipping code. TURN is
   * trusted for availability only (QUIC mutual TLS with pinned keys runs end to end), but an
   * unverified TURN server still sees the TURN credentials and the traffic metadata. */
  DARKO_ICE_FLAG_INSECURE_TURN_TLS = 8
};

typedef struct {
  /* The signaling Worker's [{"urls":[...] or "...","username":"...","credential":"..."}].
   * An {"iceServers":[...]} wrapper is also accepted. NULL or "" means host candidates only.
   * URLs that don't parse are skipped. */
  const char *ice_servers_json;
  uint32_t role;       /* DARKO_ICE_CONTROLLING or DARKO_ICE_CONTROLLED */
  uint32_t max_packet; /* largest datagram darko_ice_send accepts; 0 means 1200 */
  uint32_t flags;      /* DARKO_ICE_FLAG_* */
  /* 0 selects the default: 200 ms, 5000 ms, 15000 ms and 2000 ms respectively. */
  uint32_t check_interval_ms, disconnected_timeout_ms, failed_timeout_ms, keepalive_ms;
} darko_ice_config_t;

typedef struct {
  uint32_t route;          /* DARKO_ICE_ROUTE_* */
  uint32_t relay_protocol; /* DARKO_ICE_RELAY_* */
  uint32_t local_is_ipv6;  /* 1 if the local candidate's address is IPv6 */
  uint64_t rtt_us;         /* latest STUN round-trip time on the pair; 0 if not yet measured */
  char local_addr[64];     /* "ip:port" or "[ipv6]:port", NUL-terminated */
  char remote_addr[64];
} darko_ice_path_t;

typedef struct {
  void *ctx;
  /* A local candidate to trickle to the peer: `cand` is NUL-terminated and `len` excludes the NUL.
   * len 0 (cand "") means gathering is done: send end-of-candidates. */
  void (*on_local_candidate)(void *ctx, const char *cand, size_t len);
  void (*on_state)(void *ctx, uint32_t state); /* DARKO_ICE_NEW ... DARKO_ICE_CLOSED */
  /* The selected pair changed. `path` is valid only during the call. */
  void (*on_selected_path)(void *ctx, const darko_ice_path_t *path);
  /* The receive ring went from empty to non-empty (edge-triggered). Call darko_ice_recv_batch
   * until it returns 0: only a call that returns 0 re-arms this callback. */
  void (*on_readable)(void *ctx);
} darko_ice_callbacks_t;

#ifndef DARKO_ICE_NO_PROTOTYPES /* defined only inside the cgo build, whose prototypes are Go's */

/* Creates an agent. Returns 0 on failure and writes a NUL-terminated reason into err (if err_cap > 0).
 * Never calls a callback before it returns. */
darko_ice_t darko_ice_new(const darko_ice_config_t *cfg, darko_ice_callbacks_t cb, char *err, size_t err_cap);

/* Copies this agent's ICE ufrag and password, NUL-terminated. 0 ok, -1 bad handle or buffer too small. */
int darko_ice_local_credentials(darko_ice_t h, char *ufrag, size_t ucap, char *pwd, size_t pcap);

/* Starts gathering. Candidates arrive through on_local_candidate. 0 ok, -1 error. */
int darko_ice_gather(darko_ice_t h);

/* Adds one remote candidate (with or without the "candidate:" prefix). len 0 means end of candidates
 * and is accepted as a no-op. 0 ok, -1 error (unparseable or unusable candidate). */
int darko_ice_add_remote_candidate(darko_ice_t h, const char *cand, size_t len);

/* Starts connectivity checks against the peer's credentials and returns at once (Dial when
 * CONTROLLING, Accept when CONTROLLED). Progress arrives through on_state and on_selected_path.
 * After darko_ice_restart, call it again with the peer's new credentials. 0 ok, -1 error. */
int darko_ice_connect(darko_ice_t h, const char *remote_ufrag, const char *remote_pwd);

/* Moves up to max_pkts received datagrams into buf, packed back to back: packet i starts at the sum
 * of lens[0..i). Stops early when the next packet wouldn't fit in cap. Returns the packet count;
 * 0 means the ring is empty and re-arms on_readable. Never blocks. */
size_t darko_ice_recv_batch(darko_ice_t h, uint8_t *buf, size_t cap, uint16_t *lens, size_t max_pkts);

/* Copies one datagram into the transmit ring. A writer thread sends it, so this never blocks,
 * even on TURN-over-TCP/TLS backpressure. The ring holds 128 datagrams (about 154 KB at 1200 B,
 * bounding the queueing delay). When it is full, the OLDEST queued datagram is dropped to make
 * room (drop-head), so the newest (QUIC's latest ACK, PING or input) is always queued.
 * Returns 0 if queued (including after such a drop), -2 if len is 0 or greater than max_packet,
 * -3 if the handle is closed or unknown. -1 (formerly "ring full") is no longer returned. */
int darko_ice_send(darko_ice_t h, const uint8_t *pkt, size_t len);

/* The currently selected pair. 0 ok, -1 none selected yet (or bad handle). */
int darko_ice_selected_path(darko_ice_t h, darko_ice_path_t *out);

/* ICE restart in place: new local credentials, candidates dropped. A non-empty ice_servers_json
 * replaces the STUN/TURN servers; NULL or "" keeps them. Then read the new credentials, call
 * darko_ice_gather, and darko_ice_connect with the peer's new credentials. The datagram path
 * (rings, writer, reader) survives. 0 ok, -1 error. */
int darko_ice_restart(darko_ice_t h, const char *ice_servers_json);

/* Closes the agent and its sockets. Idempotent, and safe to call concurrently. No callback
 * runs after it returns (it waits for any callback in flight). */
void darko_ice_close(darko_ice_t h);

/* "DarkoICE <version> (pion/ice v4.4.10; <go version>)". Static storage, never freed. */
const char *darko_ice_version(void);

#endif /* DARKO_ICE_NO_PROTOTYPES */

#ifdef __cplusplus
}
#endif

#endif /* DARKO_ICE_H */
