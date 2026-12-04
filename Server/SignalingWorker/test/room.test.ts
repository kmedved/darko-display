// The Durable Object glue (room.ts) and the edge router (index.ts) against an in-memory
// stand-in for DurableObjectState + hibernatable WebSockets. The 101 upgrade itself needs
// workerd: `npm run dev` + a client exercise that end to end.

import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { type Attachment, DETACHED_KEY } from "../src/core";
import type { Env } from "../src/env";
import worker from "../src/index";
import { Room } from "../src/room";

class FakeWS {
  sent: string[] = [];
  closed: { code?: number; reason?: string } | undefined;
  att: unknown = null;
  constructor(readonly tags: string[]) {}
  send(m: string) {
    if (this.closed) throw new Error("closed");
    this.sent.push(m);
  }
  close(code?: number, reason?: string) {
    if (this.closed) throw new Error("already closed");
    this.closed = { code, reason };
  }
  serializeAttachment(a: unknown) {
    this.att = structuredClone(a);
  }
  deserializeAttachment() {
    return structuredClone(this.att);
  }
  json(): Record<string, unknown>[] {
    return this.sent.map((s) => JSON.parse(s));
  }
}

class FakeCtx {
  sockets: FakeWS[] = [];
  autoResponse: unknown;
  alarm: number | null = null;
  store = new Map<string, unknown>();
  blocked: Promise<unknown>[] = [];
  readonly id: { equals(o: { name: string }): boolean };
  readonly storage = {
    get: async (k: string) => structuredClone(this.store.get(k)),
    put: async (k: string, v: unknown) => void this.store.set(k, structuredClone(v)),
    setAlarm: async (t: number) => void (this.alarm = t),
  };
  constructor(name: string) {
    this.id = { equals: (o) => o.name === name };
  }
  add(id: string, att: Attachment | null): FakeWS {
    const ws = new FakeWS([id]);
    ws.att = att;
    this.sockets.push(ws);
    return ws;
  }
  getWebSockets(tag?: string) {
    return this.sockets.filter((s) => tag === undefined || s.tags.includes(tag));
  }
  getTags(ws: FakeWS) {
    return ws.tags;
  }
  setWebSocketAutoResponse(pair: unknown) {
    this.autoResponse = pair;
  }
  blockConcurrencyWhile<T>(fn: () => Promise<T>): Promise<T> {
    const p = fn();
    this.blocked.push(p);
    return p;
  }
  /** The client went away: the runtime stops listing it. */
  drop(ws: FakeWS) {
    this.sockets = this.sockets.filter((s) => s !== ws);
  }
}

const ROOM = "a".repeat(64);
const env = {
  ROOMS: { idFromName: (name: string) => ({ name }) },
  TURN_TTL_S: "14400",
} as unknown as Env;

const make = async (ctx: FakeCtx) => {
  const room = new Room(ctx as unknown as DurableObjectState, env);
  await Promise.all(ctx.blocked);
  return room;
};
const asWS = (ws: FakeWS) => ws as unknown as WebSocket;
const att = (a: Partial<Attachment> & { id: string }): Attachment => ({ room: ROOM, at: Date.now(), rw: Date.now(), rc: 0, ...a });

let warn: ReturnType<typeof vi.spyOn>;
beforeEach(() => {
  vi.stubGlobal(
    "WebSocketRequestResponsePair",
    class {
      constructor(
        readonly request: string,
        readonly response: string,
      ) {}
    },
  );
  warn = vi.spyOn(console, "warn").mockImplementation(() => {});
});
afterEach(() => {
  vi.unstubAllGlobals();
  vi.useRealTimers();
  warn.mockRestore();
});

describe("Room (Durable Object glue)", () => {
  it("answers ping with pong in the runtime and starts empty", async () => {
    const ctx = new FakeCtx(ROOM);
    await make(ctx);
    expect(ctx.autoResponse).toEqual({ request: "ping", response: "pong" });
    expect(ctx.blocked).toHaveLength(0);
  });

  it("rebuilds from socket attachments on wake and routes messages by tag", async () => {
    const ctx = new FakeCtx(ROOM);
    const host = ctx.add("h", att({ id: "h", role: "host", fp: "f".repeat(64) }));
    const viewer = ctx.add(
      "v",
      att({ id: "v", role: "viewer", fp: "e".repeat(64), sid: "s1", host: "h", users: ["uv", "uh"] }),
    );
    const dead = ctx.add("x", null); // closed by us before hibernating: never restored
    const room = await make(ctx);
    expect(host.sent).toEqual([]); // healthy room: reconcile is silent

    await room.webSocketMessage(asWS(viewer), JSON.stringify({ t: "sig", sid: "s1", kind: "cand", data: "c" }));
    expect(host.json()).toEqual([{ t: "sig", sid: "s1", kind: "cand", data: "c" }]);
    await room.webSocketMessage(asWS(dead), JSON.stringify({ t: "sig", sid: "s1", kind: "cand" }));
    expect(host.sent).toHaveLength(1);

    // The rate counter went through to the attachment.
    expect((viewer.att as Attachment).rc).toBe(1);

    // Client closes (e.g. Cloudflare recycling the socket with 1001): handshake completed,
    // host told, TURN left to expire rather than revoked; the usernames go to the ledger.
    ctx.drop(viewer);
    await room.webSocketClose(asWS(viewer), 1001, "going away", true);
    expect(viewer.closed).toEqual({ code: 1001, reason: "going away" });
    expect(host.json().at(-1)).toEqual({ t: "peer-gone", sid: "s1" });
    expect(warn).not.toHaveBeenCalled(); // no revoke attempted (it would fail: no secrets)
    expect(ctx.store.get(DETACHED_KEY)).toEqual([
      { fp: "e".repeat(64), users: ["uv", "uh"], exp: expect.any(Number) as number },
    ]);

    // Removing that viewer from the allowlist still revokes the detached credentials.
    await room.webSocketMessage(asWS(host), JSON.stringify({ t: "allow", v: 1, fps: [] }));
    expect(host.json().at(-1)).toEqual({ t: "allow-ok", v: 1 });
    expect(warn).toHaveBeenCalledTimes(2);
    expect(String(warn.mock.calls[0]![0])).toMatch(/turn revoke failed: .*not configured/);
    expect(ctx.store.get(DETACHED_KEY)).toEqual([]);
  });

  it("echoes a peer close it can send, and answers reserved codes with 1000", async () => {
    const ctx = new FakeCtx(ROOM);
    const a = ctx.add("a", att({ id: "a", nonce: "n", exp: Date.now() + 30_000 }));
    const b = ctx.add("b", att({ id: "b", nonce: "n", exp: Date.now() + 30_000 }));
    const room = await make(ctx);
    await room.webSocketClose(asWS(a), 4000, "app", true);
    await room.webSocketClose(asWS(b), 1005, "", false);
    expect(a.closed).toEqual({ code: 4000, reason: "app" });
    expect(b.closed).toEqual({ code: 1000, reason: "" });
  });

  it("closing a socket nulls its attachment so it never comes back", async () => {
    const ctx = new FakeCtx(ROOM);
    const p = ctx.add("p", att({ id: "p", nonce: "n", exp: Date.now() + 30_000 }));
    const room = await make(ctx);
    await room.webSocketMessage(asWS(p), "not json");
    expect(p.closed).toEqual({ code: 4400, reason: "bad-request" });
    expect(p.att).toBeNull();
    expect(p.json()).toEqual([{ t: "error", code: "bad-request" }]);
  });

  it("reconciles on wake: a session whose host is gone ends", async () => {
    const ctx = new FakeCtx(ROOM);
    const viewer = ctx.add("v", att({ id: "v", role: "viewer", fp: "e".repeat(64), sid: "s1", host: "gone", users: ["a", "b"] }));
    await make(ctx);
    expect(viewer.json()).toEqual([{ t: "peer-gone", sid: "s1" }]);
    expect(viewer.closed).toEqual({ code: 1000, reason: "peer-gone" });
    expect(viewer.att).toBeNull();
  });

  it("the alarm sweeps unauthenticated sockets past 10 s", async () => {
    vi.useFakeTimers({ toFake: ["Date"] });
    const t0 = Date.now();
    const ctx = new FakeCtx(ROOM);
    const p = ctx.add("p", att({ id: "p", at: t0 - 4_000, nonce: "n", exp: t0 + 26_000 }));
    const room = await make(ctx);
    expect(ctx.alarm).toBe(t0 + 6_000);
    expect(p.closed).toBeUndefined();
    vi.setSystemTime(t0 + 6_000);
    await room.alarm();
    expect(p.closed).toEqual({ code: 4408, reason: "auth-timeout" });
  });

  it("fetch refuses a mismatched room, a missing upgrade, and a full pending queue", async () => {
    const ctx = new FakeCtx(ROOM);
    for (let i = 0; i < 8; i++) ctx.add(`p${i}`, att({ id: `p${i}`, nonce: "n", exp: Date.now() + 30_000 }));
    const room = await make(ctx);
    const req = (room: string, headers: Record<string, string> = { Upgrade: "websocket" }) =>
      new Request(`https://relay.example/v1/rooms/${room}/ws`, { headers });
    expect((await room.fetch(req("b".repeat(64)))).status).toBe(400);
    expect((await room.fetch(req(ROOM, {}))).status).toBe(426);
    const full = await room.fetch(req(ROOM));
    expect(full.status).toBe(429);
    expect(full.headers.get("Retry-After")).toBe("10");
  });
});

describe("edge router (index.ts)", () => {
  const forwarded: Request[] = [];
  const routedEnv = {
    ROOMS: {
      idFromName: (name: string) => ({ name }),
      get: (id: { name: string }) => ({
        fetch: async (r: Request) => {
          forwarded.push(r);
          return new Response(`room ${id.name}`);
        },
      }),
    },
  } as unknown as Env;
  type Incoming = Parameters<typeof worker.fetch>[0];
  const call = (path: string, init: RequestInit = {}) =>
    worker.fetch(new Request(`https://relay.example${path}`, init) as Incoming, routedEnv);

  beforeEach(() => void forwarded.splice(0));

  it("GET /health → 200 ok", async () => {
    const res = await call("/health");
    expect(res.status).toBe(200);
    expect(await res.text()).toBe("ok");
    expect((await call("/health", { method: "POST" })).status).toBe(405);
  });

  it("routes a valid upgrade to idFromName(room)", async () => {
    const res = await call(`/v1/rooms/${ROOM}/ws`, { headers: { Upgrade: "WebSocket" } });
    expect(await res.text()).toBe(`room ${ROOM}`);
    expect(forwarded).toHaveLength(1);
  });

  it("rejects bad rooms, methods, missing upgrades and unknown paths without touching a room", async () => {
    const ws = { headers: { Upgrade: "websocket" } };
    expect((await call(`/v1/rooms/${ROOM.slice(1)}/ws`, ws)).status).toBe(400);
    expect((await call(`/v1/rooms/${ROOM.toUpperCase()}/ws`, ws)).status).toBe(400);
    expect((await call(`/v1/rooms/${ROOM}g/ws`, ws)).status).toBe(400);
    expect((await call(`/v1/rooms/${ROOM}/ws`)).status).toBe(426);
    expect((await call(`/v1/rooms/${ROOM}/ws`, { ...ws, method: "POST" })).status).toBe(405);
    expect((await call(`/v1/rooms/${ROOM}/ws/x`, ws)).status).toBe(404);
    expect((await call("/", ws)).status).toBe(404);
    expect(forwarded).toHaveLength(0);
  });
});
