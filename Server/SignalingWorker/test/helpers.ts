import { type Role, authMessage, fingerprint, roomFor, toBase64 } from "../src/auth";
import { type Attachment, type Ports, RoomCore, type ServerMessage } from "../src/core";
import type { HostPolicy } from "../src/fleet";
import { CloudflareTurn, type FetchFn, type Turn } from "../src/turn";

export const TTL = 14_400;
const utf8 = new TextEncoder();

// ---- keys & signatures (WebCrypto stands in for the Swift client) -----------------------

export interface Key {
  pub: Uint8Array;
  priv: CryptoKey;
  fp: string;
  room: string;
}

export async function newKey(): Promise<Key> {
  const kp = (await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, [
    "sign",
    "verify",
  ])) as CryptoKeyPair;
  const pub = new Uint8Array((await crypto.subtle.exportKey("raw", kp.publicKey)) as ArrayBuffer);
  const fp = await fingerprint(pub);
  return { pub, priv: kp.privateKey, fp, room: await roomFor(fp) };
}

/** Minimal DER INTEGER for an unsigned big-endian value. */
function derInt(b: Uint8Array): number[] {
  let i = 0;
  while (i < b.length - 1 && b[i] === 0) i++;
  const v = [...b.subarray(i)];
  if (v[0]! & 0x80) v.unshift(0);
  return [0x02, v.length, ...v];
}

/** Raw P1363 `r ‖ s` (WebCrypto) → X9.62 DER (what SecKeyCreateSignature returns). */
export function rawToDer(raw: Uint8Array): Uint8Array {
  const r = derInt(raw.subarray(0, 32));
  const s = derInt(raw.subarray(32, 64));
  return new Uint8Array([0x30, r.length + s.length, ...r, ...s]);
}

export async function signRaw(priv: CryptoKey, message: string | Uint8Array): Promise<Uint8Array> {
  const data = typeof message === "string" ? utf8.encode(message) : message;
  return new Uint8Array(await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, priv, data));
}

export async function signDer(priv: CryptoKey, message: string | Uint8Array): Promise<Uint8Array> {
  return rawToDer(await signRaw(priv, message));
}

// ---- fake Cloudflare Realtime API ------------------------------------------------------------

const ALL_TURN_URLS = [
  "turn:turn.cloudflare.com:3478?transport=udp",
  "turn:turn.cloudflare.com:3478?transport=tcp",
  "turns:turn.cloudflare.com:5349?transport=tcp",
  "turn:turn.cloudflare.com:53?transport=udp",
  "turn:turn.cloudflare.com:80?transport=tcp",
  "turns:turn.cloudflare.com:443?transport=tcp",
];

export interface ApiCall {
  url: string;
  method: string;
  auth: string | null;
  body: unknown;
}

export class FakeCloudflare {
  calls: ApiCall[] = [];
  /** `generate-ice-servers` answers 404/405 like an old API; legacy `/generate` serves. */
  modernStatus: number | null = null;
  mintStatus = 201;
  revokeStatus = 204;
  private n = 0;

  fetch: FetchFn = async (url, init) => {
    const body = typeof init.body === "string" ? JSON.parse(init.body) : undefined;
    this.calls.push({ url, method: init.method ?? "GET", auth: new Headers(init.headers).get("Authorization"), body });
    if (url.endsWith("/revoke")) return new Response(null, { status: this.revokeStatus });
    if (url.endsWith("/credentials/generate-ice-servers")) {
      if (this.modernStatus !== null) return new Response("nope", { status: this.modernStatus });
      if (this.mintStatus >= 300) return new Response("boom", { status: this.mintStatus });
      const n = ++this.n;
      return Response.json(
        {
          iceServers: [
            { urls: ["stun:stun.cloudflare.com:3478", "stun:stun.cloudflare.com:53"] },
            { urls: ALL_TURN_URLS, username: `user-${n}`, credential: `cred-${n}` },
          ],
        },
        { status: 201 },
      );
    }
    if (url.endsWith("/credentials/generate")) {
      if (this.mintStatus >= 300) return new Response("boom", { status: this.mintStatus });
      const n = ++this.n;
      return Response.json(
        {
          iceServers: {
            urls: ["stun:stun.cloudflare.com:3478", ...ALL_TURN_URLS],
            username: `legacy-${n}`,
            credential: `cred-${n}`,
          },
        },
        { status: 201 },
      );
    }
    return new Response("unexpected", { status: 500 });
  };

  get mints(): ApiCall[] {
    return this.calls.filter((c) => /\/credentials\/generate(-ice-servers)?$/.test(c.url));
  }

  get revoked(): string[] {
    return this.calls.filter((c) => c.url.endsWith("/revoke")).map((c) => decodeURIComponent(c.url.split("/").at(-2)!));
  }
}

// ---- RoomCore harness ------------------------------------------------------------------------

/** A Host policy enrolling exactly these keys (what a parsed ALLOWED_HOST_FPS gives). */
export const enrolled = (...keys: Key[]): HostPolicy => ({ kind: "enrolled", fps: new Set(keys.map((k) => k.fp)) });

export interface HelloOverrides {
  nonce?: string;
  ts?: number;
  dev?: string;
  /** What the signature covers, when it should differ from what is sent. */
  signRole?: Role;
  signRoom?: string;
  signNonce?: string;
  signer?: Key;
}

export class Harness {
  now = Date.UTC(2026, 11, 3, 12, 0, 0);
  readonly sent = new Map<string, ServerMessage[]>();
  readonly closed = new Map<string, { code: number; reason: string }>();
  /** What `persist` wrote: the hibernation source of truth (Room nulls it on close). */
  readonly atts = new Map<string, Attachment>();
  readonly alarms: number[] = [];
  readonly logs: string[] = [];
  readonly store = new Map<string, unknown>();
  readonly cf = new FakeCloudflare();
  readonly turn: Turn;
  core: RoomCore;
  private seq = 0;

  constructor(
    readonly room: string,
    /** Fleet enrollment; changing it takes effect at the next `hibernate()`, like a redeploy. */
    public hosts: HostPolicy,
    turn?: Turn,
  ) {
    this.turn = turn ?? new CloudflareTurn("key-id", "api-token", this.cf.fetch);
    this.core = new RoomCore(room, this.ports(), TTL, hosts);
  }

  ports(): Ports {
    return {
      storage: {
        get: async <T>(k: string) => structuredClone(this.store.get(k)) as T | undefined,
        put: async <T>(k: string, v: T) => void this.store.set(k, structuredClone(v)),
      },
      turn: this.turn,
      clock: () => this.now,
      random: (n) => crypto.getRandomValues(new Uint8Array(n)),
      send: (id, msg) => {
        if (!this.sent.has(id)) this.sent.set(id, []);
        this.sent.get(id)!.push(structuredClone(msg));
      },
      close: (id, code, reason) => {
        this.closed.set(id, { code, reason });
        this.atts.delete(id);
      },
      persist: (id, att) => void this.atts.set(id, structuredClone(att)),
      schedule: (at) => void this.alarms.push(at),
      log: (msg) => void this.logs.push(msg),
    };
  }

  /** Hibernation: drop the core, rebuild one from the persisted attachments + storage only. */
  async hibernate(): Promise<void> {
    const restored = [...this.atts.values()].map((a) => structuredClone(a));
    this.core = new RoomCore(this.room, this.ports(), TTL, this.hosts, restored);
    await this.core.reconcile();
  }

  connect(): string {
    const id = `s${++this.seq}`;
    this.core.accept(id);
    return id;
  }

  /** The client went away (Room calls onClose; the runtime forgets the attachment). */
  async disconnect(id: string): Promise<void> {
    this.atts.delete(id);
    await this.core.onClose(id);
  }

  msgs(id: string): ServerMessage[] {
    return this.sent.get(id) ?? [];
  }

  last(id: string): ServerMessage | undefined {
    return this.msgs(id).at(-1);
  }

  of<T extends ServerMessage["t"]>(id: string, t: T): Extract<ServerMessage, { t: T }>[] {
    return this.msgs(id).filter((m): m is Extract<ServerMessage, { t: T }> => m.t === t);
  }

  challenge(id: string): { nonce: string; exp: number } {
    const c = this.of(id, "challenge")[0];
    if (!c) throw new Error(`no challenge for ${id}`);
    return c;
  }

  isOpen(id: string): boolean {
    return !this.closed.has(id) && this.core.attachment(id) !== undefined;
  }

  async send(id: string, msg: unknown): Promise<void> {
    await this.core.onMessage(id, typeof msg === "string" ? msg : JSON.stringify(msg));
  }

  async helloMessage(id: string, key: Key, role: Role, o: HelloOverrides = {}): Promise<Record<string, unknown>> {
    const nonce = o.nonce ?? this.challenge(id).nonce;
    const ts = o.ts ?? this.now;
    const signed = authMessage(o.signRole ?? role, o.signRoom ?? this.room, o.signNonce ?? nonce, ts);
    const sig = await signDer((o.signer ?? key).priv, signed);
    return { t: "hello", role, nonce, pub: toBase64(key.pub), ts, sig: toBase64(sig), dev: o.dev ?? `${role}-device` };
  }

  async hello(id: string, key: Key, role: Role, o: HelloOverrides = {}): Promise<Record<string, unknown>> {
    const msg = await this.helloMessage(id, key, role, o);
    await this.send(id, msg);
    return msg;
  }

  /** Connects and authenticates the host, optionally publishing an allowlist. */
  async host(key: Key, allow?: { v: number; fps: string[] }): Promise<string> {
    const id = this.connect();
    await this.hello(id, key, "host");
    if (allow) await this.send(id, { t: "allow", ...allow });
    return id;
  }

  async viewer(key: Key, dev?: string): Promise<string> {
    const id = this.connect();
    await this.hello(id, key, "viewer", dev === undefined ? {} : { dev });
    return id;
  }

  sid(viewerId: string): string {
    const w = this.of(viewerId, "welcome")[0];
    if (!w) throw new Error(`no welcome for ${viewerId}: ${JSON.stringify(this.msgs(viewerId))}`);
    return w.sid;
  }
}

/** A `Turn` whose mints resolve only when the test says so. */
export class DeferredTurn implements Turn {
  pending: { cid: string; resolve: (username: string) => void; reject: (e: Error) => void }[] = [];
  revoked: string[] = [];

  mint(_ttl: number, customIdentifier: string) {
    return new Promise<{ username: string; iceServers: { urls: string[]; username: string; credential: string }[] }>(
      (resolve, reject) => {
        this.pending.push({
          cid: customIdentifier,
          resolve: (username) =>
            resolve({ username, iceServers: [{ urls: ["turn:t.example:3478?transport=udp"], username, credential: "c" }] }),
          reject,
        });
      },
    );
  }

  async revoke(username: string): Promise<void> {
    this.revoked.push(username);
  }
}

/** A `Turn` that mints through `inner` but whose revokes finish only when the test says so. */
export class GatedRevokeTurn implements Turn {
  /** Usernames whose revoke has been asked for, and those whose revoke has finished. */
  readonly asked: string[] = [];
  readonly done: string[] = [];
  private release!: () => void;
  private readonly gate = new Promise<void>((resolve) => {
    this.release = resolve;
  });

  constructor(private readonly inner: Turn) {}

  mint(ttl: number, customIdentifier: string) {
    return this.inner.mint(ttl, customIdentifier);
  }

  async revoke(username: string): Promise<void> {
    this.asked.push(username);
    await this.gate;
    this.done.push(username);
  }

  /** Lets every revoke asked for so far (and any later one) finish. */
  open(): void {
    this.release();
  }
}

/** Polls until `cond` holds (WebCrypto completes on later macrotasks). */
export async function until(cond: () => boolean, ms = 2000): Promise<void> {
  const end = Date.now() + ms;
  while (!cond()) {
    if (Date.now() > end) throw new Error("until: timed out");
    await new Promise((r) => setTimeout(r, 1));
  }
}
