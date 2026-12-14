// One relay room (one Host key) as a pure state machine. `Room` (room.ts) wires the ports
// to the Durable Object; tests wire them to fakes. All socket state lives in `Attachment`s,
// which `persist` writes through to `WebSocket.serializeAttachment`, so a hibernated room
// rebuilds exactly from `ctx.getWebSockets()`.
//
// TURN revocation follows intent, not sockets. Media runs over ICE/TURN, independent of this
// WebSocket, and the socket drops for reasons that say nothing about the media: Cloudflare
// recycles long-lived Worker sockets (1001), NATs drop idle TCP. So only an explicit `bye`
// or an allowlist removal revokes a session's credentials. Any other end (disconnect, host
// takeover, a protocol close) detaches the session: its usernames go to the `detached`
// ledger and expire with their TTL, unless the viewer leaves the allowlist first.

import { HEX64, type Role, fromBase64, hex, isP256Point, roomFor, toBase64, verifyHello } from "./auth";
import { type HostPolicy, hostAllowed } from "./fleet";
import type { IceServer, Turn, TurnCredential } from "./turn";

export const LIMITS = {
  challengeMs: 30_000,
  skewMs: 30_000,
  /** A socket must authenticate this soon after accept: a real client answers its challenge in one round trip. */
  authDeadlineMs: 3_000,
  /** Unauthenticated sockets per room; a newcomer past this evicts the oldest silent one. */
  maxPending: 8,
  maxSessions: 2,
  /** Every frame, except an authenticated Host's `allow`. */
  maxMessageBytes: 4096,
  /** An authenticated Host's `allow`: 256 key IDs are about 17.2 KB of JSON. */
  maxAllowBytes: 24_576,
  messagesPerMinute: 200,
  mintsPerHour: 30,
  maxAllow: 256,
  /** `hello.dev`, in UTF-8 bytes (what the Swift client cuts it to). */
  maxDev: 64,
  /** Detached sessions remembered for allowlist revocation; past this the oldest are revoked. */
  maxDetached: 64,
} as const;

export const CloseCode = {
  normal: 1000, //          bye / peer-gone
  tooBig: 1009, //          message over 4 KB (a host's allow: 24 KB)
  internal: 1011, //        TURN mint failed
  tryAgain: 1013, //        evicted: the oldest of 8 sockets pending auth, to admit a newer one
  badRequest: 4400, //      malformed or out-of-order message
  authFailed: 4401, //      nonce, challenge age, clock skew, signature
  forbidden: 4403, //       host key not enrolled or for another room, viewer not allowlisted, viewer sent allow
  hostOffline: 4404,
  authTimeout: 4408, //     no valid hello within 3 s
  replaced: 4409, //        a newer host socket took over
  rateLimited: 4429, //     200 msgs/min, or 30 mints/h per fingerprint
  busy: 4503, //            room already has 2 sessions
} as const;

export const SIG_KINDS = ["cred", "cand", "eoc", "restart"] as const;
export type SigKind = (typeof SIG_KINDS)[number];

/** Everything known about one socket. Serializable; written on every change. */
export interface Attachment {
  id: string;
  room: string;
  /** Accept time (ms): the auth deadline counts from here. */
  at: number;
  /** Challenge nonce; removed by the first `hello` (single use). */
  nonce?: string;
  exp?: number;
  /** Set once authenticated. */
  role?: Role;
  fp?: string;
  dev?: string;
  /** Viewer only, once welcomed: its session, the host socket, [viewer, host] TURN usernames. */
  sid?: string;
  host?: string;
  users?: string[];
  /** Fixed one-minute rate window: start (ms) and messages counted in it. */
  rw: number;
  rc: number;
}

export type ServerMessage =
  | { t: "challenge"; nonce: string; exp: number }
  | { t: "ready"; v: number }
  | { t: "allow-ok"; v: number }
  | { t: "welcome"; sid: string; ice: IceServer[] }
  | { t: "incoming"; sid: string; viewerFp: string; dev: string; ice: IceServer[] }
  | { t: "sig"; sid: string; kind: SigKind; data?: unknown }
  | { t: "peer-gone"; sid: string }
  | { t: "host-offline" }
  | { t: "error"; code: string; v?: number; sid?: string };

export interface KV {
  get<T>(key: string): Promise<T | undefined>;
  put<T>(key: string, value: T): Promise<void>;
}

export interface Ports {
  storage: KV;
  turn: Turn;
  clock(): number;
  random(n: number): Uint8Array;
  send(id: string, msg: ServerMessage): void;
  close(id: string, code: number, reason: string): void;
  /** Write-through of a socket's state (WebSocket.serializeAttachment). */
  persist(id: string, att: Attachment): void;
  /** Wake `sweepExpired` at `at` (ms) (DurableObjectStorage.setAlarm). */
  schedule(at: number): void;
  log?(msg: string): void;
}

export interface Allow {
  v: number;
  fps: string[];
}

/** A welcomed session that just ended: the viewer's key ID and its [viewer, host] TURN usernames. */
interface Ended {
  fp: string;
  users: string[];
}

/** A session whose socket went away without a `bye`: its credentials may still carry media. */
export interface Detached extends Ended {
  /** Latest possible credential expiry (ms): detach time + TTL. Pruned after this. */
  exp: number;
}

const ALLOW_KEY = "allow";
export const DETACHED_KEY = "detached";
const mintKey = (fp: string) => `mint:${fp}`;
const HOUR_MS = 3_600_000;
const utf8 = new TextEncoder();

type Msg = Record<string, unknown>;
const isObj = (x: unknown): x is Msg => typeof x === "object" && x !== null && !Array.isArray(x);

/** Over `limit` bytes of UTF-8 (or binary). */
function tooBig(data: string | ArrayBuffer, limit: number): boolean {
  if (typeof data !== "string") return data.byteLength > limit;
  if (data.length > limit) return true; // UTF-8 never shorter than UTF-16
  if (data.length * 3 <= limit) return false;
  return utf8.encode(data).length > limit;
}

export class RoomCore {
  private readonly conns = new Map<string, Attachment>();
  /** Viewers between auth and `welcome` (TURN mint in flight): they hold a session slot. */
  private readonly joining = new Set<string>();
  private allow: Allow | undefined;
  /**
   * `allow` messages run one at a time, in arrival order: a newer version's `allow-ok` never overtakes an
   * older one's teardown (the host takes an ack of v as "every removal up to v is in effect").
   */
  private allowChain: Promise<void> = Promise.resolve();

  constructor(
    readonly room: string,
    private readonly ports: Ports,
    private readonly ttlS: number,
    /** Which keys may host (fleet enrollment); checked before anything else a host hello does. */
    private readonly hosts: HostPolicy,
    restored: Iterable<Attachment> = [],
  ) {
    for (const a of restored) if (a.room === room) this.conns.set(a.id, a);
  }

  // ---- queries -------------------------------------------------------------------------

  attachment(id: string): Attachment | undefined {
    return this.conns.get(id);
  }

  pendingCount(): number {
    let n = 0;
    for (const a of this.conns.values()) if (!a.role) n++;
    return n;
  }

  hostId(): string | undefined {
    for (const a of this.conns.values()) if (a.role === "host") return a.id;
    return undefined;
  }

  sessionCount(): number {
    let n = this.joining.size;
    for (const a of this.conns.values()) if (a.role === "viewer" && a.sid) n++;
    return n;
  }

  // ---- socket events -------------------------------------------------------------------

  /**
   * A socket was accepted: challenge it. A newcomer is never refused: with 8 already pending,
   * the oldest silent one is closed with 1013 to make room. Refusing newcomers instead would let
   * 8 sockets that never speak, reopened every few seconds, lock the room's own Host and
   * Viewers out for good; this way a squatter has to outpace a real client's one round trip.
   */
  accept(id: string): void {
    const next = this.sweep();
    this.evictPending(LIMITS.maxPending - 1);
    const now = this.ports.clock();
    const att: Attachment = {
      id,
      room: this.room,
      at: now,
      nonce: toBase64(this.ports.random(32)),
      exp: now + LIMITS.challengeMs,
      rw: now,
      rc: 0,
    };
    this.conns.set(id, att);
    this.ports.persist(id, att);
    this.ports.send(id, { t: "challenge", nonce: att.nonce!, exp: att.exp! });
    this.ports.schedule(next ?? now + LIMITS.authDeadlineMs); // the earliest pending deadline
  }

  /**
   * Closes pending sockets (1013) until at most `keep` remain: silent ones (challenge still
   * unanswered) before any whose hello is being verified, oldest first.
   */
  private evictPending(keep: number): void {
    const pending = [...this.conns.values()].filter((a) => !a.role);
    if (pending.length <= keep) return;
    const silentFirst = (a: Attachment) => (a.nonce === undefined ? 1 : 0);
    pending.sort((a, b) => silentFirst(a) - silentFirst(b) || a.at - b.at);
    for (const a of pending.slice(0, pending.length - keep)) {
      this.ports.send(a.id, { t: "error", code: "too-many-pending" });
      this.teardown(a.id, [CloseCode.tryAgain, "too-many-pending"]);
    }
  }

  async onMessage(id: string, data: string | ArrayBuffer): Promise<void> {
    const att = this.conns.get(id);
    if (!att) return;
    // 4 KB for every frame but an authenticated Host's `allow`, which may carry 256 key IDs.
    const cap = att.role === "host" ? LIMITS.maxAllowBytes : LIMITS.maxMessageBytes;
    if (tooBig(data, cap)) return this.fail(id, CloseCode.tooBig, "too-big");
    if (typeof data !== "string") return this.fail(id, CloseCode.badRequest, "bad-request");
    let msg: unknown;
    try {
      msg = JSON.parse(data);
    } catch {
      return this.fail(id, CloseCode.badRequest, "bad-request");
    }
    if (!isObj(msg) || typeof msg.t !== "string") return this.fail(id, CloseCode.badRequest, "bad-request");
    if (msg.t !== "allow" && cap > LIMITS.maxMessageBytes && tooBig(data, LIMITS.maxMessageBytes)) {
      return this.fail(id, CloseCode.tooBig, "too-big");
    }

    if (!att.role) {
      // Unauthenticated: exactly one message, and it is `hello`.
      if (msg.t !== "hello") return this.fail(id, CloseCode.badRequest, "bad-request");
      return this.hello(att, msg);
    }

    const now = this.ports.clock();
    if (now - att.rw >= 60_000) {
      att.rw = now;
      att.rc = 0;
    }
    att.rc++;
    this.ports.persist(id, att);
    if (att.rc > LIMITS.messagesPerMinute) return this.fail(id, CloseCode.rateLimited, "rate-limited");

    switch (msg.t) {
      case "sig":
        return this.sig(att, msg);
      case "bye":
        return this.bye(att, msg);
      case "allow":
        if (att.role !== "host") return this.fail(id, CloseCode.forbidden, "forbidden");
        return this.allowMsg(att, msg);
      case "hello":
        return this.fail(id, CloseCode.badRequest, "bad-request");
      default:
        this.ports.send(id, { t: "error", code: "unknown-type" });
    }
  }

  /**
   * The socket closed or errored (client side, or after our own close). Peers hear
   * `peer-gone`, but TURN is not revoked: the drop may be the network or Cloudflare
   * recycling the socket while ICE/TURN media is healthy.
   */
  async onClose(id: string): Promise<void> {
    await this.detach(this.teardown(id, null));
  }

  /** Closes sockets still unauthenticated `authDeadlineMs` after accept; re-arms the alarm (Room.alarm). */
  sweepExpired(): void {
    const next = this.sweep();
    if (next !== null) this.ports.schedule(next);
  }

  /** Closes expired pending sockets; returns the earliest remaining deadline. */
  private sweep(): number | null {
    const now = this.ports.clock();
    let next: number | null = null;
    for (const a of [...this.conns.values()]) {
      if (a.role) continue;
      const deadline = a.at + LIMITS.authDeadlineMs;
      if (now >= deadline) {
        this.ports.send(a.id, { t: "error", code: "auth-timeout" });
        this.teardown(a.id, [CloseCode.authTimeout, "auth-timeout"]);
      } else if (next === null || deadline < next) {
        next = deadline;
      }
    }
    return next;
  }

  /**
   * After a hibernation wake: settle anything the restored attachments can't support
   * (a host the policy no longer admits, an interrupted join, a session whose host socket is
   * gone, two hosts), then sweep. A healthy room is left untouched.
   */
  async reconcile(): Promise<void> {
    // A host outside the policy is cut off, and its sessions' TURN revoked rather than detached.
    const refused: Ended[] = [];
    let retired = false;
    for (const a of [...this.conns.values()]) {
      if (a.role !== "host" || hostAllowed(this.hosts, a.fp ?? "")) continue;
      retired = true;
      this.ports.send(a.id, { t: "error", code: "not-allowed" });
      refused.push(...this.teardown(a.id, [CloseCode.forbidden, "not-allowed"]));
    }
    const ended: Ended[] = [];
    const hosts = [...this.conns.values()].filter((a) => a.role === "host").sort((a, b) => b.at - a.at);
    for (const old of hosts.slice(1)) {
      this.ports.send(old.id, { t: "error", code: "replaced" });
      ended.push(...this.teardown(old.id, [CloseCode.replaced, "replaced"]));
    }
    for (const v of [...this.conns.values()]) {
      if (v.role !== "viewer" || !this.conns.has(v.id)) continue;
      if (!v.sid) {
        // Interrupted join: nothing was handed out (`users` is set together with `sid`).
        this.ports.send(v.id, { t: "error", code: "turn-unavailable" });
        this.teardown(v.id, [CloseCode.internal, "turn-unavailable"]);
      } else if (!v.host || this.conns.get(v.host)?.role !== "host") {
        this.ports.send(v.id, { t: "peer-gone", sid: v.sid });
        ended.push(...this.teardown(v.id, [CloseCode.normal, "peer-gone"], false));
      }
    }
    this.sweepExpired();
    if (retired) {
      // The room's key left ALLOWED_HOST_FPS: every credential the room still answers for is
      // revoked, including those of sessions that had already detached.
      const detached = await this.loadDetached();
      if (detached.length > 0) await this.ports.storage.put(DETACHED_KEY, []);
      await this.end([...refused, ...ended, ...detached]);
      return;
    }
    await this.end(refused);
    await this.detach(ended);
  }

  // ---- hello -------------------------------------------------------------------------

  private async hello(att: Attachment, m: Msg): Promise<void> {
    const { role, nonce, ts, dev = "" } = m;
    const pub = typeof m.pub === "string" ? fromBase64(m.pub) : null;
    const sig = typeof m.sig === "string" ? fromBase64(m.sig) : null;
    if (
      (role !== "host" && role !== "viewer") ||
      typeof nonce !== "string" ||
      typeof ts !== "number" ||
      !Number.isSafeInteger(ts) ||
      !pub ||
      !isP256Point(pub) ||
      !sig ||
      sig.length > 72 ||
      typeof dev !== "string" ||
      dev.length > LIMITS.maxDev || // UTF-8 is never shorter than UTF-16
      utf8.encode(dev).length > LIMITS.maxDev
    ) {
      return this.fail(att.id, CloseCode.badRequest, "bad-request");
    }

    // Consume the challenge before anything can fail: one hello per nonce, ever.
    const expected = att.nonce;
    const exp = att.exp ?? 0;
    delete att.nonce;
    delete att.exp;
    this.ports.persist(att.id, att);

    const now = this.ports.clock();
    if (expected === undefined || nonce !== expected) return this.fail(att.id, CloseCode.authFailed, "bad-nonce");
    if (now > exp) return this.fail(att.id, CloseCode.authFailed, "challenge-expired");
    if (Math.abs(now - ts) > LIMITS.skewMs) return this.fail(att.id, CloseCode.authFailed, "clock-skew");

    const fp = await verifyHello({ role, room: this.room, nonce: expected, ts, pub, sig });
    if (!this.conns.has(att.id)) return;
    if (!fp) return this.fail(att.id, CloseCode.authFailed, "bad-signature");
    return role === "host" ? this.registerHost(att, fp, dev) : this.joinViewer(att, fp, dev);
  }

  private async registerHost(att: Attachment, fp: string, dev: string): Promise<void> {
    // Fleet enrollment first, before anything is replaced, stored or minted: a key outside
    // ALLOWED_HOST_FPS learns nothing more, not even whether it owns this room.
    if (!hostAllowed(this.hosts, fp)) {
      this.ports.log?.(`host not enrolled, refused: ${fp} (${this.hosts.kind === "none" ? "ALLOWED_HOST_FPS is empty" : "not in ALLOWED_HOST_FPS"})`);
      return this.fail(att.id, CloseCode.forbidden, "not-allowed");
    }
    // Then possession of the key whose room this is *is* the registration.
    const owns = (await roomFor(fp)) === this.room;
    if (!this.conns.has(att.id)) return;
    if (!owns) return this.fail(att.id, CloseCode.forbidden, "wrong-room");
    const allow = await this.loadAllow();
    if (!this.conns.has(att.id)) return;

    // A host reconnecting its signaling socket takes over. The old socket's viewers hear
    // `peer-gone`, but their media may be fine, so their credentials are only detached.
    const older = [...this.conns.values()].filter((a) => a.role === "host" && a.id !== att.id);
    const ended: Ended[] = [];
    for (const old of older) {
      this.ports.send(old.id, { t: "error", code: "replaced" });
      ended.push(...this.teardown(old.id, [CloseCode.replaced, "replaced"]));
    }
    this.authenticate(att, "host", fp, dev);
    this.ports.send(att.id, { t: "ready", v: allow.v });
    await this.detach(ended);
  }

  private async joinViewer(att: Attachment, fp: string, dev: string): Promise<void> {
    const id = att.id;
    this.authenticate(att, "viewer", fp, dev);
    // The allowlist before presence: a key the Host never approved learns nothing, not even
    // whether the Host is online.
    const allow = await this.loadAllow();
    if (!this.conns.has(id)) return;
    if (!allow.fps.includes(fp)) return this.fail(id, CloseCode.forbidden, "not-allowed");
    if (!this.hostId()) return this.hostOffline(id);
    if (this.sessionCount() >= LIMITS.maxSessions) return this.fail(id, CloseCode.busy, "busy");

    this.joining.add(id); // holds the session slot across the awaits below
    if (!(await this.chargeMint(fp))) {
      this.joining.delete(id);
      return this.conns.has(id) ? this.fail(id, CloseCode.rateLimited, "rate-limited") : undefined;
    }
    if (!this.conns.has(id)) return;

    const sid = hex(this.ports.random(12));
    const cid = `${this.room}:${sid}`;
    const minted = await Promise.allSettled([this.ports.turn.mint(this.ttlS, cid), this.ports.turn.mint(this.ttlS, cid)]);
    this.joining.delete(id);
    const ok = minted.filter((r): r is PromiseFulfilledResult<TurnCredential> => r.status === "fulfilled").map((r) => r.value);
    const users = ok.map((c) => c.username);
    if (ok.length !== 2) {
      for (const r of minted) if (r.status === "rejected") this.ports.log?.(`turn mint failed: ${String(r.reason)}`);
      await this.revoke(users);
      return this.conns.has(id) ? this.fail(id, CloseCode.internal, "turn-unavailable") : undefined;
    }

    // Re-check everything that may have changed while minting.
    const host = this.hostId();
    if (!this.conns.has(id) || !host || !this.allow?.fps.includes(fp)) {
      if (this.conns.has(id)) {
        if (!host) this.hostOffline(id);
        else this.fail(id, CloseCode.forbidden, "not-allowed");
      }
      return this.revoke(users);
    }

    const [viewerCred, hostCred] = ok as [TurnCredential, TurnCredential];
    att.sid = sid;
    att.host = host;
    att.users = users;
    this.ports.persist(id, att);
    this.ports.send(id, { t: "welcome", sid, ice: viewerCred.iceServers });
    this.ports.send(host, { t: "incoming", sid, viewerFp: fp, dev, ice: hostCred.iceServers });
  }

  private authenticate(att: Attachment, role: Role, fp: string, dev: string): void {
    const now = this.ports.clock();
    att.role = role;
    att.fp = fp;
    att.dev = dev;
    att.rw = now;
    att.rc = 0;
    this.ports.persist(att.id, att);
  }

  private hostOffline(id: string): void {
    this.ports.send(id, { t: "host-offline" });
    this.teardown(id, [CloseCode.hostOffline, "host-offline"]);
  }

  /** Sliding one-hour window of session mints per viewer fingerprint, in storage. */
  private async chargeMint(fp: string): Promise<boolean> {
    const now = this.ports.clock();
    const recent = ((await this.ports.storage.get<number[]>(mintKey(fp))) ?? []).filter((t) => now - t < HOUR_MS);
    if (recent.length >= LIMITS.mintsPerHour) return false;
    recent.push(now);
    await this.ports.storage.put(mintKey(fp), recent);
    return true;
  }

  // ---- authenticated messages ---------------------------------------------------------

  private allowMsg(att: Attachment, m: Msg): Promise<void> {
    const run = this.allowChain.then(() => this.applyAllow(att, m));
    this.allowChain = run.catch(() => {});
    return run;
  }

  private async applyAllow(att: Attachment, m: Msg): Promise<void> {
    const { v, fps } = m;
    if (
      typeof v !== "number" ||
      !Number.isSafeInteger(v) ||
      v < 0 ||
      !Array.isArray(fps) ||
      fps.length > LIMITS.maxAllow ||
      !fps.every((f) => typeof f === "string" && HEX64.test(f))
    ) {
      return this.fail(att.id, CloseCode.badRequest, "bad-request");
    }
    const current = await this.loadAllow();
    if (!this.conns.has(att.id)) return;
    if (v <= current.v) {
      this.ports.send(att.id, { t: "error", code: "allow-rollback", v: current.v });
      return;
    }
    const next: Allow = { v, fps: [...new Set(fps as string[])] };
    this.allow = next;
    await this.ports.storage.put(ALLOW_KEY, next);

    // A viewer taken off the list loses its live session and every unexpired TURN
    // credential minted for it now, including those of sessions that already detached.
    // The ack waits for that teardown, so a host that hears allow-ok knows the removal
    // has taken effect here, not merely been stored.
    const ended: Ended[] = [];
    for (const c of [...this.conns.values()]) {
      if (c.role === "viewer" && c.sid && !next.fps.includes(c.fp!)) {
        this.ports.send(c.id, { t: "error", code: "not-allowed" });
        ended.push(...this.teardown(c.id, [CloseCode.forbidden, "not-allowed"]));
      }
    }
    const detached = await this.loadDetached();
    const kept = detached.filter((d) => next.fps.includes(d.fp));
    if (kept.length !== detached.length) {
      await this.ports.storage.put(DETACHED_KEY, kept);
      ended.push(...detached.filter((d) => !next.fps.includes(d.fp)));
    }
    await this.end(ended);
    if (this.conns.has(att.id)) this.ports.send(att.id, { t: "allow-ok", v });
  }

  private sig(att: Attachment, m: Msg): Promise<void> | void {
    const { sid, kind } = m;
    if (typeof sid !== "string" || !SIG_KINDS.includes(kind as SigKind)) {
      return this.fail(att.id, CloseCode.badRequest, "bad-request");
    }
    const peer = this.peerOf(att, sid);
    if (!peer) {
      this.ports.send(att.id, { t: "error", code: "unknown-session", sid });
      return;
    }
    const out: ServerMessage = { t: "sig", sid, kind: kind as SigKind };
    if ("data" in m) out.data = m.data;
    this.ports.send(peer, out);
  }

  private async bye(att: Attachment, m: Msg): Promise<void> {
    const { sid } = m;
    if (typeof sid !== "string") return this.fail(att.id, CloseCode.badRequest, "bad-request");
    const peer = this.peerOf(att, sid);
    if (!peer) {
      this.ports.send(att.id, { t: "error", code: "unknown-session", sid });
      return;
    }
    // An explicit bye is the one way a party ends its own session: revoke TURN now.
    if (att.role === "viewer") {
      // The host hears peer-gone from the teardown.
      return this.end(this.teardown(att.id, [CloseCode.normal, "bye"]));
    }
    this.ports.send(peer, { t: "peer-gone", sid });
    return this.end(this.teardown(peer, [CloseCode.normal, "peer-gone"], false));
  }

  /** The other socket of session `sid`, if `att` is in it. */
  private peerOf(att: Attachment, sid: string): string | undefined {
    if (att.role === "viewer") return att.sid === sid && att.host && this.conns.has(att.host) ? att.host : undefined;
    if (att.role !== "host") return undefined;
    for (const v of this.conns.values()) {
      if (v.role === "viewer" && v.sid === sid && v.host === att.id) return v.id;
    }
    return undefined;
  }

  // ---- teardown -------------------------------------------------------------------------

  /**
   * Forgets socket `id` (closing it if `close` is given) and every session that depended on
   * it, telling surviving peers `peer-gone`. Synchronous, so no event can interleave with a
   * half-torn-down room. Returns the welcomed sessions that ended; the caller either
   * revokes them (`end`) or detaches them (`detach`).
   */
  private teardown(id: string, close: readonly [number, string] | null, notifyHost = true): Ended[] {
    const att = this.conns.get(id);
    if (!att) return [];
    this.conns.delete(id);
    this.joining.delete(id);
    if (close) this.ports.close(id, close[0], close[1]);
    if (att.role === "viewer" && att.sid) {
      if (notifyHost && att.host && this.conns.has(att.host)) {
        this.ports.send(att.host, { t: "peer-gone", sid: att.sid });
      }
      return att.users?.length ? [{ fp: att.fp!, users: att.users }] : [];
    }
    if (att.role === "host") {
      const ended: Ended[] = [];
      for (const v of [...this.conns.values()]) {
        if (v.role === "viewer" && v.host === id && v.sid) {
          this.ports.send(v.id, { t: "peer-gone", sid: v.sid });
          ended.push(...this.teardown(v.id, [CloseCode.normal, "peer-gone"], false));
        }
      }
      return ended;
    }
    return [];
  }

  /**
   * Sends `{"t":"error","code":reason}`, then closes and tears down. A protocol close is not
   * a revocation: any session it ends is detached (the host can still revoke it by
   * removing the viewer from the allowlist).
   */
  private async fail(id: string, code: number, reason: string): Promise<void> {
    this.ports.send(id, { t: "error", code: reason });
    await this.detach(this.teardown(id, [code, reason]));
  }

  /** Revokes the sessions' TURN credentials now (`bye`, allowlist removal). */
  private end(ended: Ended[]): Promise<void> {
    return this.revoke(ended.flatMap((e) => e.users));
  }

  /**
   * Leaves the sessions' credentials valid until their TTL, remembering them in storage so
   * an allowlist removal can still revoke them. Past `maxDetached` entries, the oldest are
   * revoked, so every unexpired credential is always either on a live socket or in the ledger.
   */
  private async detach(ended: Ended[]): Promise<void> {
    if (ended.length === 0) return;
    const exp = this.ports.clock() + this.ttlS * 1000;
    const ledger = await this.loadDetached();
    ledger.push(...ended.map((e) => ({ fp: e.fp, users: e.users, exp })));
    const evicted = ledger.splice(0, Math.max(0, ledger.length - LIMITS.maxDetached));
    await this.ports.storage.put(DETACHED_KEY, ledger);
    await this.end(evicted);
  }

  /** The detached-session ledger, without entries whose credentials have expired. */
  private async loadDetached(): Promise<Detached[]> {
    const now = this.ports.clock();
    return ((await this.ports.storage.get<Detached[]>(DETACHED_KEY)) ?? []).filter((d) => d.exp > now);
  }

  private async revoke(users: string[]): Promise<void> {
    if (users.length === 0) return;
    const results = await Promise.allSettled(users.map((u) => this.ports.turn.revoke(u)));
    for (const r of results) if (r.status === "rejected") this.ports.log?.(`turn revoke failed: ${String(r.reason)}`);
  }

  private async loadAllow(): Promise<Allow> {
    if (!this.allow) {
      const stored = await this.ports.storage.get<Allow>(ALLOW_KEY);
      this.allow ??= stored ?? { v: 0, fps: [] };
    }
    return this.allow;
  }
}
