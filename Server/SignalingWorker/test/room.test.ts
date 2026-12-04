// The Durable Object glue (room.ts) and the edge router (index.ts) against an in-memory
// stand-in for DurableObjectState + hibernatable WebSockets. The 101 upgrade itself needs
// workerd: `npm run dev` + a client exercise that end to end.

import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { authMessage, toBase64 } from "../src/auth";
import { type Attachment, DETACHED_KEY } from "../src/core";
import type { Env } from "../src/env";
import worker from "../src/index";
import { Room } from "../src/room";
import { type Key, newKey, signDer } from "./helpers";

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
const HOST_FP = "f".repeat(64); // the restored host below
const env = {
  ROOMS: { idFromName: (name: string) => ({ name }) },
  TURN_TTL_S: "14400",
  ALLOWED_HOST_FPS: HOST_FP,
} as unknown as Env;

const make = async (ctx: FakeCtx, e: Env = env) => {
  const room = new Room(ctx as unknown as DurableObjectState, e);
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
    const host = ctx.add("h", att({ id: "h", role: "host", fp: HOST_FP }));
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

  it("the alarm sweeps unauthenticated sockets past 3 s", async () => {
    vi.useFakeTimers({ toFake: ["Date"] });
    const t0 = Date.now();
    const ctx = new FakeCtx(ROOM);
    const p = ctx.add("p", att({ id: "p", at: t0 - 1_000, nonce: "n", exp: t0 + 29_000 }));
    const room = await make(ctx);
    expect(ctx.alarm).toBe(t0 + 2_000);
    expect(p.closed).toBeUndefined();
    vi.setSystemTime(t0 + 2_000);
    await room.alarm();
    expect(p.closed).toEqual({ code: 4408, reason: "auth-timeout" });
  });

  it("fetch refuses a mismatched room and a missing upgrade (a full pending queue evicts instead: core.test)", async () => {
    const ctx = new FakeCtx(ROOM);
    const room = await make(ctx);
    const req = (room: string, headers: Record<string, string> = { Upgrade: "websocket" }) =>
      new Request(`https://relay.example/v1/rooms/${room}/ws`, { headers });
    expect((await room.fetch(req("b".repeat(64)))).status).toBe(400);
    expect((await room.fetch(req(ROOM, {}))).status).toBe(426);
  });
});

describe("Room fleet enrollment (env → RoomCore)", () => {
  let key: Key;
  beforeEach(async () => void (key = await newKey()));

  /** A pending socket in `key`'s room that has been challenged with nonce "n". */
  const pending = (ctx: FakeCtx) => ctx.add("p", att({ id: "p", room: key.room, nonce: "n", exp: Date.now() + 30_000 }));
  const hello = async (k: Key) => {
    const ts = Date.now();
    const sig = await signDer(k.priv, authMessage("host", key.room, "n", ts));
    return JSON.stringify({ t: "hello", role: "host", nonce: "n", pub: toBase64(k.pub), ts, sig: toBase64(sig) });
  };
  const logged = (): string[] => warn.mock.calls.map((c: unknown[]) => String(c[0]));

  it("fails closed without a usable ALLOWED_HOST_FPS: refuses the room's own key and warns the operator", async () => {
    for (const allowed of [undefined, "", "  \n\t ", "nope,1234"]) {
      warn.mockClear();
      const ctx = new FakeCtx(key.room);
      const p = pending(ctx);
      const room = await make(ctx, { ...env, ALLOWED_HOST_FPS: allowed } as Env);
      await room.webSocketMessage(asWS(p), await hello(key));
      expect(p.json(), String(allowed)).toEqual([{ t: "error", code: "not-allowed" }]);
      expect(p.closed).toEqual({ code: 4403, reason: "not-allowed" });
      expect(p.att).toBeNull();
      expect(ctx.store.size).toBe(0);
      expect(logged().some((m) => /ALLOWED_HOST_FPS has no valid Host key IDs/.test(m))).toBe(true);
      expect(logged().some((m) => m.includes(`host not enrolled, refused: ${key.fp}`))).toBe(true);
    }
  });

  it("admits a host listed in a messy ALLOWED_HOST_FPS (case, commas, whitespace, junk)", async () => {
    const ctx = new FakeCtx(key.room);
    const p = pending(ctx);
    const room = await make(ctx, { ...env, ALLOWED_HOST_FPS: ` junk,${"e".repeat(64)}\n  ${key.fp.toUpperCase()} ,` } as Env);
    await room.webSocketMessage(asWS(p), await hello(key));
    expect(p.json()).toEqual([{ t: "ready", v: 0 }]);
    expect(p.closed).toBeUndefined();
    expect(logged()).toEqual([expect.stringMatching(/ignored 1 malformed entry/)]);
  });

  it("ALLOW_ANY_HOST=1 from the env admits any key while the list is empty", async () => {
    const ctx = new FakeCtx(key.room);
    const p = pending(ctx);
    const room = await make(ctx, { ...env, ALLOWED_HOST_FPS: undefined, ALLOW_ANY_HOST: "1" } as Env);
    await room.webSocketMessage(asWS(p), await hello(key));
    expect(p.json()).toEqual([{ t: "ready", v: 0 }]);
    expect(logged()).toEqual([expect.stringMatching(/ALLOW_ANY_HOST=1: any key may host/)]);
  });

  it("cuts off a restored host that ALLOWED_HOST_FPS no longer lists", async () => {
    const ctx = new FakeCtx(ROOM);
    const host = ctx.add("h", att({ id: "h", role: "host", fp: HOST_FP }));
    const viewer = ctx.add("v", att({ id: "v", role: "viewer", fp: "e".repeat(64), sid: "s1", host: "h", users: ["uv", "uh"] }));
    await make(ctx, { ...env, ALLOWED_HOST_FPS: "d".repeat(64) } as Env);
    expect(host.json()).toEqual([{ t: "error", code: "not-allowed" }]);
    expect(host.closed).toEqual({ code: 4403, reason: "not-allowed" });
    expect(viewer.json()).toEqual([{ t: "peer-gone", sid: "s1" }]);
    expect(viewer.closed).toEqual({ code: 1000, reason: "peer-gone" });
    // Revoked, not detached (the revoke itself fails here: no TURN secrets).
    expect(logged().filter((m) => /turn revoke failed/.test(m))).toHaveLength(2);
    expect(ctx.store.has(DETACHED_KEY)).toBe(false);
  });
});

describe("edge router (index.ts)", () => {
  const forwarded: Request[] = [];
  let enrolledKey: Key;
  let routedEnv: Env;
  const routed = (vars: Partial<Env>) =>
    ({
      ROOMS: {
        idFromName: (name: string) => ({ name }),
        get: (id: { name: string }) => ({
          fetch: async (r: Request) => {
            forwarded.push(r);
            return new Response(`room ${id.name}`);
          },
        }),
      },
      ...vars,
    }) as unknown as Env;
  type Incoming = Parameters<typeof worker.fetch>[0];
  const call = (path: string, init: RequestInit = {}, e: Env = routedEnv) =>
    worker.fetch(new Request(`https://relay.example${path}`, init) as Incoming, e);
  const ws = { headers: { Upgrade: "websocket" } };

  beforeEach(async () => {
    forwarded.splice(0);
    enrolledKey = await newKey();
    routedEnv = routed({ ALLOWED_HOST_FPS: ` ${"e".repeat(64)}, ${enrolledKey.fp.toUpperCase()}` });
  });

  it("GET /health → 200 ok", async () => {
    const res = await call("/health");
    expect(res.status).toBe(200);
    expect(await res.text()).toBe("ok");
    expect((await call("/health", { method: "POST" })).status).toBe(405);
  });

  it("routes a valid upgrade for an enrolled Host's room to idFromName(room)", async () => {
    const res = await call(`/v1/rooms/${enrolledKey.room}/ws`, { headers: { Upgrade: "WebSocket" } });
    expect(await res.text()).toBe(`room ${enrolledKey.room}`);
    expect(forwarded).toHaveLength(1);
  });

  it("refuses a room no enrolled Host owns with 404, before any Durable Object", async () => {
    const res = await call(`/v1/rooms/${ROOM}/ws`, ws);
    expect(res.status).toBe(404);
    expect(forwarded).toHaveLength(0);
    // Fail closed: with no valid ALLOWED_HOST_FPS no room is reachable, even a key's own.
    for (const vars of [{}, { ALLOWED_HOST_FPS: "" }, { ALLOWED_HOST_FPS: "junk" }]) {
      expect((await call(`/v1/rooms/${enrolledKey.room}/ws`, ws, routed(vars))).status).toBe(404);
    }
    // An enrolled list wins over a stray ALLOW_ANY_HOST.
    const both = routed({ ALLOWED_HOST_FPS: enrolledKey.fp, ALLOW_ANY_HOST: "1" });
    expect((await call(`/v1/rooms/${ROOM}/ws`, ws, both)).status).toBe(404);
    expect(forwarded).toHaveLength(0);
  });

  it("ALLOW_ANY_HOST=1 with no list (local development) routes any room", async () => {
    const res = await call(`/v1/rooms/${ROOM}/ws`, ws, routed({ ALLOW_ANY_HOST: "1" }));
    expect(await res.text()).toBe(`room ${ROOM}`);
  });

  it("rejects bad rooms, methods, missing upgrades and unknown paths without touching a room", async () => {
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
