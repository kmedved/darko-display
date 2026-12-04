// Cloudflare Realtime TURN: short-lived credentials per relay session.
// https://developers.cloudflare.com/realtime/turn/generate-credentials/

export interface IceServer {
  urls: string[];
  username: string;
  credential: string;
}

/** One minted credential; `username` is what `revoke` takes. */
export interface TurnCredential {
  username: string;
  iceServers: IceServer[];
}

export interface Turn {
  mint(ttl: number, customIdentifier: string): Promise<TurnCredential>;
  revoke(username: string): Promise<void>;
}

export type FetchFn = (url: string, init: RequestInit) => Promise<Response>;

export const TURN_API = "https://rtc.live.cloudflare.com/v1/turn/keys";
export const DEFAULT_TTL_S = 14_400;
/** Cloudflare caps a credential at 48 h. */
export const MAX_TTL_S = 172_800;

export class TurnError extends Error {}

/** `TURN_TTL_S` → seconds, clamped to [60, 48 h]; default 4 h. */
export function parseTtl(value: string | undefined): number {
  const n = Number(value);
  if (!Number.isInteger(n) || n <= 0) return DEFAULT_TTL_S;
  return Math.min(Math.max(n, 60), MAX_TTL_S);
}

// The five endpoints DarkoICE uses, as `scheme:port[?transport=…]`. Cloudflare also lists
// :53 and :80 alternates, which captive networks mangle and which only add useless ICE
// candidate pairs.
const KEPT = new Set([
  "stun:3478",
  "turn:3478?transport=udp",
  "turn:3478?transport=tcp",
  "turns:443?transport=tcp",
  "turns:5349?transport=tcp",
]);

/** RFC 7065 §3.1: a TURN URI without `?transport=` means UDP for `turn:` and TCP for `turns:`. */
const DEFAULT_TRANSPORT = { turn: "udp", turns: "tcp" } as const;

/** RFC 7064 §3.1 / RFC 7065 §3.1: a URI without a port means 3478, or 5349 for `turns:`. */
const DEFAULT_PORT = { stun: "3478", turn: "3478", turns: "5349" } as const;

/**
 * `scheme:host[:port][?transport=udp|tcp]`. The host is a bracketed IPv6 literal (RFC 3986
 * IP-literal: hex digits, at least one colon, and dots for an embedded IPv4) or a name / IPv4
 * address with no colon, so an omitted port is never ambiguous: an unbracketed IPv6 address
 * doesn't parse.
 */
const ICE_URL = /^(stun|turns?):(\[[0-9A-Fa-f]*:[0-9A-Fa-f:.]*\]|[^\s:/?#[\]@]+)(?::(\d+))?(?:\?transport=(udp|tcp))?$/;

/**
 * `url` in canonical form if it names one of the five kept endpoints, else null. A URI that
 * omits its port or (TURN) its transport gets the RFC 7064 / 7065 default spelled out, so
 * clients always see `scheme:host:port[?transport=…]`, and `turn:h` and `turn:h:3478` dedupe
 * with `turn:h:3478?transport=udp`. An IPv6 host keeps its brackets.
 */
export function canonicalIceUrl(url: string): string | null {
  const m = ICE_URL.exec(url);
  if (!m) return null;
  const [, scheme, host, given, givenTransport] = m as unknown as [
    string,
    "stun" | "turn" | "turns",
    string,
    string?,
    string?,
  ];
  const port = given ?? DEFAULT_PORT[scheme];
  const transport = scheme === "stun" ? givenTransport : (givenTransport ?? DEFAULT_TRANSPORT[scheme]);
  const query = transport ? `?transport=${transport}` : "";
  return KEPT.has(`${scheme}:${port}${query}`) ? `${scheme}:${host}:${port}${query}` : null;
}

export function keepIceUrl(url: string): boolean {
  return canonicalIceUrl(url) !== null;
}

/**
 * Both Cloudflare response shapes → one `[{urls, username, credential}]` entry:
 *  - `generate-ice-servers`: `{"iceServers":[{"urls":[…stun…]},{"urls":[…turn…],"username","credential"}]}`
 *  - legacy `generate`:     `{"iceServers":{"urls":[…],"username","credential"}}`
 * STUN URLs share the entry; STUN ignores the credential.
 */
export function normalizeIceServers(body: unknown): TurnCredential {
  const raw = (body as { iceServers?: unknown } | null)?.iceServers;
  const entries: unknown[] | null = Array.isArray(raw) ? raw : raw !== null && typeof raw === "object" ? [raw] : null;
  if (!entries) throw new TurnError("TURN response has no iceServers");
  const urls: string[] = [];
  let username: string | undefined;
  let credential: string | undefined;
  for (const entry of entries) {
    if (entry === null || typeof entry !== "object") throw new TurnError("bad iceServers entry");
    const e = entry as { urls?: unknown; username?: unknown; credential?: unknown };
    const list = typeof e.urls === "string" ? [e.urls] : Array.isArray(e.urls) ? e.urls : null;
    if (!list) throw new TurnError("iceServers entry has no urls");
    for (const u of list) {
      const url = typeof u === "string" ? canonicalIceUrl(u) : null;
      if (url && !urls.includes(url)) urls.push(url);
    }
    if (e.username === undefined && e.credential === undefined) continue;
    if (typeof e.username !== "string" || typeof e.credential !== "string" || !e.username || !e.credential) {
      throw new TurnError("bad TURN credential");
    }
    if (username !== undefined && (username !== e.username || credential !== e.credential)) {
      throw new TurnError("TURN response carries more than one credential");
    }
    username = e.username;
    credential = e.credential;
  }
  if (username === undefined || credential === undefined) throw new TurnError("TURN response has no credential");
  if (!urls.some((u) => u.startsWith("turn"))) throw new TurnError("TURN response has no usable TURN URL");
  return { username, iceServers: [{ urls, username, credential }] };
}

export class CloudflareTurn implements Turn {
  // A bare `fetch` reference called as a method throws "Illegal invocation" in workerd.
  constructor(
    private readonly keyId: string | undefined,
    private readonly apiToken: string | undefined,
    private readonly fetchFn: FetchFn = (url, init) => fetch(url, init),
  ) {}

  private base(): string {
    if (!this.keyId || !this.apiToken) throw new TurnError("TURN_KEY_ID / TURN_KEY_API_TOKEN not configured");
    return `${TURN_API}/${encodeURIComponent(this.keyId)}`;
  }

  async mint(ttl: number, customIdentifier: string): Promise<TurnCredential> {
    const base = this.base();
    const init: RequestInit = {
      method: "POST",
      headers: { Authorization: `Bearer ${this.apiToken}`, "Content-Type": "application/json" },
      body: JSON.stringify({ ttl, customIdentifier }),
    };
    let res = await this.fetchFn(`${base}/credentials/generate-ice-servers`, init);
    if (res.status === 404 || res.status === 405) {
      await res.body?.cancel();
      res = await this.fetchFn(`${base}/credentials/generate`, init);
    }
    if (!res.ok) {
      await res.body?.cancel();
      throw new TurnError(`TURN mint failed: HTTP ${res.status}`);
    }
    return normalizeIceServers(await res.json());
  }

  async revoke(username: string): Promise<void> {
    const res = await this.fetchFn(`${this.base()}/credentials/${encodeURIComponent(username)}/revoke`, {
      method: "POST",
      headers: { Authorization: `Bearer ${this.apiToken}` },
    });
    await res.body?.cancel();
    if (!res.ok) throw new TurnError(`TURN revoke failed: HTTP ${res.status}`);
  }
}
