import { beforeEach, describe, expect, it, vi } from "vitest";
import { toBase64 } from "../src/auth";
import { CloseCode, DETACHED_KEY, type Detached, LIMITS } from "../src/core";
import { CloudflareTurn } from "../src/turn";
import { DeferredTurn, GatedRevokeTurn, Harness, type Key, TTL, enrolled, newKey, until } from "./helpers";

let hostKey: Key;
let alice: Key; // allowlisted viewer
let bob: Key; // allowlisted viewer
let mallory: Key; // not allowlisted
let h: Harness;

beforeEach(async () => {
  [hostKey, alice, bob, mallory] = await Promise.all([newKey(), newKey(), newKey(), newKey()]);
  h = new Harness(hostKey.room, enrolled(hostKey));
});

const allowAB = () => ({ v: 1, fps: [alice.fp, bob.fp] });
/** The detached-session ledger in storage: credentials left to expire instead of revoked. */
const ledger = () => (h.store.get(DETACHED_KEY) ?? []) as Detached[];
const detachedNow = (fp: string, users: string[]): Detached => ({ fp, users, exp: h.now + TTL * 1000 });

describe("challenge", () => {
  it("challenges every accepted socket with a fresh 32-byte nonce and a 30 s expiry", () => {
    const [a, b] = [h.connect(), h.connect()];
    const ca = h.challenge(a);
    expect(ca.exp).toBe(h.now + 30_000);
    expect(atob(ca.nonce)).toHaveLength(32);
    expect(h.challenge(b).nonce).not.toBe(ca.nonce);
    expect(h.atts.get(a)).toMatchObject({ id: a, room: h.room, nonce: ca.nonce, exp: ca.exp, at: h.now });
    expect(h.alarms).toEqual([h.now + LIMITS.authDeadlineMs, h.now + LIMITS.authDeadlineMs]);
  });
});

describe("host", () => {
  it("authenticates with the room's key and gets ready with the stored allowlist version", async () => {
    const id = await h.host(hostKey);
    expect(h.msgs(id).map((m) => m.t)).toEqual(["challenge", "ready"]);
    expect(h.last(id)).toEqual({ t: "ready", v: 0 });
    expect(h.atts.get(id)).toMatchObject({ role: "host", fp: hostKey.fp, dev: "host-device" });
    expect(h.atts.get(id)!.nonce).toBeUndefined();
    expect(h.core.hostId()).toBe(id);
  });

  it("rejects a host key that does not own the room, even an enrolled one", async () => {
    h = new Harness(hostKey.room, enrolled(hostKey, alice));
    const id = h.connect();
    await h.hello(id, alice, "host"); // enrolled, valid signature, but roomFor(alice) ≠ room
    expect(h.last(id)).toEqual({ t: "error", code: "wrong-room" });
    expect(h.closed.get(id)).toEqual({ code: CloseCode.forbidden, reason: "wrong-room" });
    expect(h.core.hostId()).toBeUndefined();
  });

  it("replaces an older host socket, ending its sessions' signaling but not their TURN", async () => {
    const old = await h.host(hostKey, allowAB());
    const v = await h.viewer(alice);
    const sid = h.sid(v);
    const fresh = await h.host(hostKey);
    expect(h.closed.get(old)).toEqual({ code: CloseCode.replaced, reason: "replaced" });
    expect(h.of(old, "error")).toEqual([{ t: "error", code: "replaced" }]);
    expect(h.last(v)).toEqual({ t: "peer-gone", sid });
    expect(h.closed.get(v)?.code).toBe(CloseCode.normal);
    expect(h.cf.revoked).toEqual([]);
    expect(ledger()).toEqual([detachedNow(alice.fp, ["user-1", "user-2"])]);
    expect(h.last(fresh)).toEqual({ t: "ready", v: 1 });
    expect(h.core.hostId()).toBe(fresh);
  });
});

describe("allowlist", () => {
  it("stores a strictly newer version and acks it", async () => {
    const id = await h.host(hostKey, { v: 3, fps: [alice.fp, alice.fp] });
    expect(h.last(id)).toEqual({ t: "allow-ok", v: 3 });
    expect(h.store.get("allow")).toEqual({ v: 3, fps: [alice.fp] });
  });

  it("rejects a rollback or replay without closing the host", async () => {
    const id = await h.host(hostKey, { v: 5, fps: [alice.fp] });
    await h.send(id, { t: "allow", v: 5, fps: [mallory.fp] });
    expect(h.last(id)).toEqual({ t: "error", code: "allow-rollback", v: 5 });
    await h.send(id, { t: "allow", v: 4, fps: [mallory.fp] });
    expect(h.last(id)).toEqual({ t: "error", code: "allow-rollback", v: 5 });
    expect(h.store.get("allow")).toEqual({ v: 5, fps: [alice.fp] });
    expect(h.isOpen(id)).toBe(true);
    await h.send(id, { t: "allow", v: 6, fps: [mallory.fp] });
    expect(h.last(id)).toEqual({ t: "allow-ok", v: 6 });
  });

  it("checks rollback against storage after a cold start", async () => {
    h.store.set("allow", { v: 9, fps: [] });
    await h.hibernate();
    const id = await h.host(hostKey, { v: 8, fps: [alice.fp] });
    expect(h.of(id, "ready")).toEqual([{ t: "ready", v: 9 }]);
    expect(h.last(id)).toEqual({ t: "error", code: "allow-rollback", v: 9 });
  });

  it("refuses allow from a viewer and closes it", async () => {
    const host = await h.host(hostKey, allowAB());
    const v = await h.viewer(alice);
    const sid = h.sid(v);
    await h.send(v, { t: "allow", v: 99, fps: [alice.fp, mallory.fp] });
    expect(h.last(v)).toEqual({ t: "error", code: "forbidden" });
    expect(h.closed.get(v)).toEqual({ code: CloseCode.forbidden, reason: "forbidden" });
    expect(h.store.get("allow")).toEqual(allowAB());
    expect(h.last(host)).toEqual({ t: "peer-gone", sid });
    // A protocol close detaches; the host's kill switch is the allowlist.
    expect(h.cf.revoked).toEqual([]);
    expect(ledger()).toEqual([detachedNow(alice.fp, ["user-1", "user-2"])]);
  });

  it("rejects malformed allow messages", async () => {
    for (const bad of [
      { v: 1.5, fps: [] },
      { v: -1, fps: [] },
      { v: "2", fps: [] },
      { v: 2, fps: "x" },
      { v: 2, fps: [alice.fp.toUpperCase()] },
      { v: 2, fps: [alice.fp.slice(1)] },
    ]) {
      const hh = new Harness(hostKey.room, enrolled(hostKey));
      const id = await hh.host(hostKey);
      await hh.send(id, { t: "allow", ...bad });
      expect(hh.closed.get(id)?.code, JSON.stringify(bad)).toBe(CloseCode.badRequest);
    }
  });

  it("ends the live session of a viewer taken off the list", async () => {
    const host = await h.host(hostKey, allowAB());
    const [va, vb] = [await h.viewer(alice), await h.viewer(bob)];
    const sidA = h.sid(va);
    await h.send(host, { t: "allow", v: 2, fps: [bob.fp] });
    expect(h.last(va)).toEqual({ t: "error", code: "not-allowed" });
    expect(h.closed.get(va)?.code).toBe(CloseCode.forbidden);
    expect(h.msgs(host).slice(-2)).toEqual([
      { t: "peer-gone", sid: sidA },
      { t: "allow-ok", v: 2 },
    ]);
    expect(h.isOpen(vb)).toBe(true);
    expect(h.cf.revoked.sort()).toEqual(["user-1", "user-2"]);
  });

  it("acks only once the removed viewers' TURN credentials are revoked, live and detached", async () => {
    const cf = new Harness(hostKey.room, enrolled(hostKey)).cf;
    const turn = new GatedRevokeTurn(new CloudflareTurn("key-id", "api-token", cf.fetch));
    const g = new Harness(hostKey.room, enrolled(hostKey), turn);
    const host = await g.host(hostKey, allowAB());
    expect(g.last(host)).toEqual({ t: "allow-ok", v: 1 });
    const vb = await g.viewer(bob);
    await g.disconnect(vb); // bob's session detaches: its credentials wait in the ledger
    await g.viewer(alice); // alice's is live

    const pending = g.send(host, { t: "allow", v: 2, fps: [] });
    await until(() => turn.asked.length === 4);
    expect(g.store.get("allow")).toEqual({ v: 2, fps: [] }); // stored, but not yet in effect
    expect(g.of(host, "allow-ok")).toEqual([{ t: "allow-ok", v: 1 }]);
    expect(turn.done).toEqual([]);

    turn.open();
    await pending;
    expect(turn.done.sort()).toEqual(["user-1", "user-2", "user-3", "user-4"]);
    expect(g.last(host)).toEqual({ t: "allow-ok", v: 2 });
  });

  it("acks versions in order: a newer allow waits for the older one's teardown", async () => {
    const cf = new Harness(hostKey.room, enrolled(hostKey)).cf;
    const turn = new GatedRevokeTurn(new CloudflareTurn("key-id", "api-token", cf.fetch));
    const g = new Harness(hostKey.room, enrolled(hostKey), turn);
    const host = await g.host(hostKey, allowAB());
    await g.viewer(alice);

    const two = g.send(host, { t: "allow", v: 2, fps: [bob.fp] }); // alice's revocation is gated
    await until(() => turn.asked.length === 2);
    const three = g.send(host, { t: "allow", v: 3, fps: [bob.fp] }); // nothing to tear down
    await new Promise((r) => setTimeout(r, 5));
    expect(g.of(host, "allow-ok")).toEqual([{ t: "allow-ok", v: 1 }]);

    turn.open();
    await Promise.all([two, three]);
    expect(g.of(host, "allow-ok").map((m) => m.v)).toEqual([1, 2, 3]);
    expect(g.store.get("allow")).toEqual({ v: 3, fps: [bob.fp] });
  });

  it("skips the ack when the host is gone before revocation finishes", async () => {
    const cf = new Harness(hostKey.room, enrolled(hostKey)).cf;
    const turn = new GatedRevokeTurn(new CloudflareTurn("key-id", "api-token", cf.fetch));
    const g = new Harness(hostKey.room, enrolled(hostKey), turn);
    const host = await g.host(hostKey, allowAB());
    await g.viewer(alice);

    const pending = g.send(host, { t: "allow", v: 2, fps: [bob.fp] });
    await until(() => turn.asked.length === 2);
    await g.disconnect(host);
    turn.open();
    await pending;
    expect(turn.done.sort()).toEqual(["user-1", "user-2"]); // revocation still completes
    expect(g.of(host, "allow-ok")).toEqual([{ t: "allow-ok", v: 1 }]);
    expect(g.store.get("allow")).toEqual({ v: 2, fps: [bob.fp] });
  });
});

describe("hello verification", () => {
  it("rejects a challenge older than 30 s", async () => {
    await h.host(hostKey, allowAB());
    const id = h.connect();
    h.now += 30_001;
    await h.hello(id, alice, "viewer"); // ts is current: only the challenge is stale
    expect(h.last(id)).toEqual({ t: "error", code: "challenge-expired" });
    expect(h.closed.get(id)).toEqual({ code: CloseCode.authFailed, reason: "challenge-expired" });
    expect(h.cf.calls).toHaveLength(0);
  });

  it("accepts ts skew up to 30 s and rejects beyond", async () => {
    await h.host(hostKey, allowAB());
    for (const [skew, ok] of [
      [-30_000, true],
      [30_000, true],
      [-30_001, false],
      [30_001, false],
    ] as const) {
      const id = h.connect();
      await h.hello(id, alice, "viewer", { ts: h.now + skew });
      if (ok) {
        expect(h.of(id, "welcome"), `skew ${skew}`).toHaveLength(1);
        await h.send(id, { t: "bye", sid: h.sid(id) });
      } else {
        expect(h.closed.get(id), `skew ${skew}`).toEqual({ code: CloseCode.authFailed, reason: "clock-skew" });
      }
    }
  });

  it("a hello replayed on a second socket fails the nonce check", async () => {
    await h.host(hostKey, allowAB());
    const first = h.connect();
    const captured = await h.hello(first, alice, "viewer");
    expect(h.of(first, "welcome")).toHaveLength(1);

    const second = h.connect();
    await h.send(second, captured);
    expect(h.last(second)).toEqual({ t: "error", code: "bad-nonce" });
    expect(h.closed.get(second)).toEqual({ code: CloseCode.authFailed, reason: "bad-nonce" });

    // Echoing the new nonce doesn't help: the signature covers the old one.
    const third = h.connect();
    await h.send(third, { ...captured, nonce: h.challenge(third).nonce });
    expect(h.closed.get(third)).toEqual({ code: CloseCode.authFailed, reason: "bad-signature" });
    expect(h.cf.mints).toHaveLength(2); // only the first socket's session
  });

  it("the nonce is single-use even on its own socket", async () => {
    const id = h.connect();
    const msg = await h.helloMessage(id, alice, "viewer", { signRole: "host" }); // will fail
    await h.send(id, msg);
    expect(h.closed.get(id)?.reason).toBe("bad-signature");
    expect(h.atts.has(id)).toBe(false);
    await h.send(id, msg); // socket is gone; nothing happens
    expect(h.msgs(id).filter((m) => m.t === "error")).toHaveLength(1);
  });

  it("a signature for another room fails", async () => {
    await h.host(hostKey, allowAB());
    const id = h.connect();
    await h.hello(id, alice, "viewer", { signRoom: alice.room });
    expect(h.closed.get(id)).toEqual({ code: CloseCode.authFailed, reason: "bad-signature" });
  });

  it("a role swap fails", async () => {
    await h.host(hostKey, allowAB());
    const asHost = h.connect();
    await h.hello(asHost, hostKey, "viewer", { signRole: "host" });
    expect(h.closed.get(asHost)?.reason).toBe("bad-signature");
    const asViewer = h.connect();
    await h.hello(asViewer, hostKey, "host", { signRole: "viewer" });
    expect(h.closed.get(asViewer)?.reason).toBe("bad-signature");
  });

  it("a signature by a different key fails", async () => {
    const id = h.connect();
    await h.hello(id, hostKey, "host", { signer: mallory });
    expect(h.closed.get(id)?.reason).toBe("bad-signature");
  });

  it("malformed hellos and out-of-order messages close with 4400", async () => {
    const good = async (id: string) => h.helloMessage(id, alice, "viewer");
    const cases: [string, (id: string) => Promise<unknown>][] = [
      ["not json", async () => "{"],
      ["not an object", async () => "[1]"],
      ["no type", async () => ({ role: "host" })],
      ["sig before hello", async () => ({ t: "sig", sid: "x", kind: "cand" })],
      ["bad role", async (id) => ({ ...(await good(id)), role: "admin" })],
      ["ts not integer", async (id) => ({ ...(await good(id)), ts: h.now + 0.5 })],
      ["ts string", async (id) => ({ ...(await good(id)), ts: String(h.now) })],
      ["short pub", async (id) => ({ ...(await good(id)), pub: toBase64(alice.pub.subarray(1)) })],
      ["pub not base64", async (id) => ({ ...(await good(id)), pub: "!!!!" })],
      ["missing nonce", async (id) => ({ ...(await good(id)), nonce: undefined })],
      ["huge dev", async (id) => ({ ...(await good(id)), dev: "x".repeat(65) })],
    ];
    for (const [name, make] of cases) {
      const id = h.connect();
      await h.send(id, await make(id));
      expect(h.closed.get(id), name).toEqual({ code: CloseCode.badRequest, reason: "bad-request" });
    }
    const bin = h.connect();
    await h.core.onMessage(bin, new ArrayBuffer(8));
    expect(h.closed.get(bin)?.code).toBe(CloseCode.badRequest);
  });

  it("a second hello after authenticating closes the socket", async () => {
    const id = await h.host(hostKey);
    await h.send(id, await h.helloMessage(id, hostKey, "host"));
    expect(h.closed.get(id)?.code).toBe(CloseCode.badRequest);
    expect(h.core.hostId()).toBeUndefined();
  });
});

describe("viewer join", () => {
  it("mints exactly two credentials with the TTL and room:sid identifier, then welcomes both sides", async () => {
    const host = await h.host(hostKey, allowAB());
    const v = await h.viewer(alice, "Alice's iPhone");
    const welcome = h.of(v, "welcome")[0]!;
    const incoming = h.of(host, "incoming")[0]!;
    expect(welcome.sid).toMatch(/^[0-9a-f]{24}$/);

    expect(h.cf.mints).toHaveLength(2);
    for (const call of h.cf.mints) {
      expect(call.url).toBe("https://rtc.live.cloudflare.com/v1/turn/keys/key-id/credentials/generate-ice-servers");
      expect(call.auth).toBe("Bearer api-token");
      expect(call.body).toEqual({ ttl: TTL, customIdentifier: `${h.room}:${welcome.sid}` });
    }

    const urls = [
      "stun:stun.cloudflare.com:3478",
      "turn:turn.cloudflare.com:3478?transport=udp",
      "turn:turn.cloudflare.com:3478?transport=tcp",
      "turns:turn.cloudflare.com:5349?transport=tcp",
      "turns:turn.cloudflare.com:443?transport=tcp",
    ];
    expect(welcome).toEqual({ t: "welcome", sid: welcome.sid, ice: [{ urls, username: "user-1", credential: "cred-1" }] });
    expect(incoming).toEqual({
      t: "incoming",
      sid: welcome.sid,
      viewerFp: alice.fp,
      dev: "Alice's iPhone",
      ice: [{ urls, username: "user-2", credential: "cred-2" }],
    });
    expect(h.atts.get(v)).toMatchObject({ role: "viewer", fp: alice.fp, sid: welcome.sid, host, users: ["user-1", "user-2"] });
  });

  it("uses the legacy endpoint when generate-ice-servers is missing", async () => {
    h.cf.modernStatus = 404;
    await h.host(hostKey, allowAB());
    const v = await h.viewer(alice);
    expect(h.of(v, "welcome")[0]!.ice[0]!.username).toMatch(/^legacy-/);
    expect(h.cf.mints.map((c) => c.url.split("/").at(-1))).toEqual([
      "generate-ice-servers",
      "generate-ice-servers",
      "generate",
      "generate",
    ]);
  });

  it("an unlisted viewer is rejected and TURN is never called", async () => {
    await h.host(hostKey, allowAB());
    const v = await h.viewer(mallory);
    expect(h.last(v)).toEqual({ t: "error", code: "not-allowed" });
    expect(h.closed.get(v)).toEqual({ code: CloseCode.forbidden, reason: "not-allowed" });
    expect(h.cf.calls).toHaveLength(0);
    expect([...h.store.keys()]).toEqual(["allow"]); // no rate-limit row for strangers
  });

  it("with the host offline: an allowlisted viewer hears host-offline, nothing is minted", async () => {
    const host = await h.host(hostKey, allowAB());
    await h.disconnect(host); // the stored allowlist outlives the host's socket
    const v = await h.viewer(alice);
    expect(h.msgs(v).map((m) => m.t)).toEqual(["challenge", "host-offline"]);
    expect(h.closed.get(v)).toEqual({ code: CloseCode.hostOffline, reason: "host-offline" });
    expect(h.cf.calls).toHaveLength(0);
  });

  it("the allowlist is checked before presence: a stranger never learns whether the host is online", async () => {
    const offline = await h.viewer(mallory); // no host, no allowlist yet
    await h.host(hostKey, allowAB());
    const online = await h.viewer(mallory);
    for (const v of [offline, online]) {
      expect(h.last(v)).toEqual({ t: "error", code: "not-allowed" });
      expect(h.closed.get(v)).toEqual({ code: CloseCode.forbidden, reason: "not-allowed" });
    }
    expect(h.cf.calls).toHaveLength(0);
  });

  it("allows at most 2 live sessions per room", async () => {
    await h.host(hostKey, allowAB());
    const [a, b] = [await h.viewer(alice), await h.viewer(bob)];
    const c = await h.viewer(alice);
    expect(h.last(c)).toEqual({ t: "error", code: "busy" });
    expect(h.closed.get(c)?.code).toBe(CloseCode.busy);
    expect(h.cf.mints).toHaveLength(4);
    await h.send(a, { t: "bye", sid: h.sid(a) });
    const d = await h.viewer(alice);
    expect(h.of(d, "welcome")).toHaveLength(1);
    expect(h.isOpen(b)).toBe(true);
  });

  it("counts a join still minting against the session cap", async () => {
    const turn = new DeferredTurn();
    const hd = new Harness(hostKey.room, enrolled(hostKey), turn);
    await hd.host(hostKey, allowAB());
    const p1 = hd.viewer(alice);
    const p2 = hd.viewer(bob);
    await until(() => turn.pending.length === 4);
    expect(hd.core.sessionCount()).toBe(2);
    const v3 = await hd.viewer(alice);
    expect(hd.last(v3)).toEqual({ t: "error", code: "busy" });
    expect(turn.pending).toHaveLength(4);
    turn.pending.forEach((p, i) => p.resolve(`u${i}`));
    const [v1, v2] = await Promise.all([p1, p2]);
    expect(hd.of(v1, "welcome")).toHaveLength(1);
    expect(hd.of(v2, "welcome")).toHaveLength(1);
    expect(hd.core.sessionCount()).toBe(2);
  });

  it("enforces 30 mints per fingerprint per hour", async () => {
    await h.host(hostKey, allowAB());
    for (let i = 0; i < LIMITS.mintsPerHour; i++) {
      const v = await h.viewer(alice);
      await h.send(v, { t: "bye", sid: h.sid(v) });
      h.now += 60_000;
    }
    const over = await h.viewer(alice);
    expect(h.last(over)).toEqual({ t: "error", code: "rate-limited" });
    expect(h.closed.get(over)?.code).toBe(CloseCode.rateLimited);
    expect(h.cf.mints).toHaveLength(2 * LIMITS.mintsPerHour);

    const other = await h.viewer(bob); // per fingerprint
    expect(h.of(other, "welcome")).toHaveLength(1);
    await h.send(other, { t: "bye", sid: h.sid(other) });

    h.now += 31 * 60_000; // the oldest mints slide out of the hour
    const later = await h.viewer(alice);
    expect(h.of(later, "welcome")).toHaveLength(1);
  });

  it("a mint failure closes the viewer 1011 and revokes the half that succeeded", async () => {
    const turn = new DeferredTurn();
    const hd = new Harness(hostKey.room, enrolled(hostKey), turn);
    const host = await hd.host(hostKey, allowAB());
    const p = hd.viewer(alice);
    await until(() => turn.pending.length === 2);
    turn.pending[0]!.resolve("ok-1");
    turn.pending[1]!.reject(new Error("HTTP 500"));
    const v = await p;
    expect(hd.last(v)).toEqual({ t: "error", code: "turn-unavailable" });
    expect(hd.closed.get(v)?.code).toBe(CloseCode.internal);
    expect(turn.revoked).toEqual(["ok-1"]);
    expect(hd.of(host, "incoming")).toHaveLength(0);
  });

  it("if the host leaves while minting, the credentials are revoked and the viewer hears host-offline", async () => {
    const turn = new DeferredTurn();
    const hd = new Harness(hostKey.room, enrolled(hostKey), turn);
    const host = await hd.host(hostKey, allowAB());
    const p = hd.viewer(alice);
    await until(() => turn.pending.length === 2);
    await hd.disconnect(host);
    turn.pending.forEach((x, i) => x.resolve(`u${i}`));
    const v = await p;
    expect(hd.last(v)).toEqual({ t: "host-offline" });
    expect(hd.closed.get(v)?.code).toBe(CloseCode.hostOffline);
    expect(turn.revoked.sort()).toEqual(["u0", "u1"]);
  });

  it("if the viewer leaves while minting, the credentials are revoked and the host hears nothing", async () => {
    const turn = new DeferredTurn();
    const hd = new Harness(hostKey.room, enrolled(hostKey), turn);
    const host = await hd.host(hostKey, allowAB());
    const p = hd.viewer(alice);
    await until(() => turn.pending.length === 2);
    const v = [...hd.atts.values()].find((a) => a.role === "viewer")!.id;
    await hd.disconnect(v);
    turn.pending.forEach((x, i) => x.resolve(`u${i}`));
    await p;
    expect(turn.revoked.sort()).toEqual(["u0", "u1"]);
    expect(hd.msgs(host).map((m) => m.t)).toEqual(["challenge", "ready", "allow-ok"]);
    expect(hd.core.sessionCount()).toBe(0);
  });
});

describe("sig forwarding", () => {
  it("reaches only the session peer, with two concurrent sessions in one room", async () => {
    const host = await h.host(hostKey, allowAB());
    const [a, b] = [await h.viewer(alice), await h.viewer(bob)];
    const [sidA, sidB] = [h.sid(a), h.sid(b)];
    const before = (id: string) => h.msgs(id).length;
    const [nh, na, nb] = [before(host), before(a), before(b)];

    await h.send(a, { t: "sig", sid: sidA, kind: "cred", data: { ufrag: "uf", pwd: "pw" }, extra: "dropped" });
    expect(h.msgs(host).slice(nh)).toEqual([{ t: "sig", sid: sidA, kind: "cred", data: { ufrag: "uf", pwd: "pw" } }]);
    expect(h.msgs(b)).toHaveLength(nb);

    await h.send(host, { t: "sig", sid: sidB, kind: "cand", data: "candidate:1 1 udp 2130706431 192.0.2.1 5000 typ host" });
    expect(h.last(b)).toEqual({ t: "sig", sid: sidB, kind: "cand", data: "candidate:1 1 udp 2130706431 192.0.2.1 5000 typ host" });
    expect(h.msgs(a)).toHaveLength(na);

    await h.send(host, { t: "sig", sid: sidA, kind: "eoc" });
    expect(h.last(a)).toEqual({ t: "sig", sid: sidA, kind: "eoc" });
    await h.send(a, { t: "sig", sid: sidA, kind: "restart", data: null });
    expect(h.last(host)).toEqual({ t: "sig", sid: sidA, kind: "restart", data: null });

    // A viewer can't address the other session.
    const hostCount = h.msgs(host).length;
    await h.send(a, { t: "sig", sid: sidB, kind: "cand", data: "x" });
    expect(h.last(a)).toEqual({ t: "error", code: "unknown-session", sid: sidB });
    expect(h.msgs(host)).toHaveLength(hostCount);
    expect(h.msgs(b).filter((m) => m.t === "sig")).toHaveLength(1);
    expect(h.isOpen(a)).toBe(true);
  });

  it("rejects an unknown kind", async () => {
    await h.host(hostKey, allowAB());
    const a = await h.viewer(alice);
    await h.send(a, { t: "sig", sid: h.sid(a), kind: "pixels", data: "x" });
    expect(h.closed.get(a)?.code).toBe(CloseCode.badRequest);
  });

  it("closes 1009 on a message over 4 KB", async () => {
    const host = await h.host(hostKey, allowAB());
    const a = await h.viewer(alice);
    const sid = h.sid(a);
    const frame = (data: string) => JSON.stringify({ t: "sig", sid, kind: "cand", data });
    const pad = 4096 - frame("").length;
    await h.send(a, frame("x".repeat(pad))); // exactly 4096 bytes: fine
    expect(h.last(host)).toMatchObject({ t: "sig", kind: "cand" });
    await h.send(a, frame("x".repeat(pad + 1)));
    expect(h.closed.get(a)).toEqual({ code: CloseCode.tooBig, reason: "too-big" });
    expect(h.last(host)).toEqual({ t: "peer-gone", sid });
    expect(h.cf.revoked).toEqual([]);
    expect(ledger()).toEqual([detachedNow(alice.fp, ["user-1", "user-2"])]);
  });

  it("counts UTF-8 bytes, not UTF-16 units, and limits unauthenticated sockets too", async () => {
    const id = h.connect();
    await h.send(id, "€".repeat(1366)); // 1366 chars, 4098 bytes
    expect(h.closed.get(id)?.code).toBe(CloseCode.tooBig);
    const bin = h.connect();
    await h.core.onMessage(bin, new ArrayBuffer(4097));
    expect(h.closed.get(bin)?.code).toBe(CloseCode.tooBig);
  });

  it("allows 200 messages per minute per socket, closes on the 201st", async () => {
    const host = await h.host(hostKey, allowAB());
    const a = await h.viewer(alice);
    const sid = h.sid(a);
    for (let i = 0; i < LIMITS.messagesPerMinute; i++) await h.send(a, { t: "sig", sid, kind: "cand", data: `c${i}` });
    expect(h.of(host, "sig")).toHaveLength(200);
    h.now += 59_999;
    await h.send(a, { t: "sig", sid, kind: "cand", data: "one too many" });
    expect(h.closed.get(a)).toEqual({ code: CloseCode.rateLimited, reason: "rate-limited" });
    expect(h.of(host, "sig")).toHaveLength(200);
    expect(h.last(host)).toEqual({ t: "peer-gone", sid });
  });

  it("the rate window resets after a minute", async () => {
    const host = await h.host(hostKey, allowAB());
    const a = await h.viewer(alice);
    const sid = h.sid(a);
    for (let round = 0; round < 3; round++) {
      for (let i = 0; i < 200; i++) await h.send(a, { t: "sig", sid, kind: "cand", data: i });
      h.now += 60_000;
    }
    expect(h.isOpen(a)).toBe(true);
    expect(h.of(host, "sig")).toHaveLength(600);
  });
});

describe("session end", () => {
  it("viewer bye revokes both usernames and tells the host peer-gone", async () => {
    const host = await h.host(hostKey, allowAB());
    const a = await h.viewer(alice);
    const sid = h.sid(a);
    await h.send(a, { t: "bye", sid });
    expect(h.last(host)).toEqual({ t: "peer-gone", sid });
    expect(h.closed.get(a)).toEqual({ code: CloseCode.normal, reason: "bye" });
    expect(h.cf.revoked.sort()).toEqual(["user-1", "user-2"]);
    expect(h.cf.calls.filter((c) => c.url.endsWith("/revoke")).every((c) => c.auth === "Bearer api-token")).toBe(true);
    expect(h.core.sessionCount()).toBe(0);
  });

  it("host bye ends only that session and tells the viewer peer-gone", async () => {
    const host = await h.host(hostKey, allowAB());
    const [a, b] = [await h.viewer(alice), await h.viewer(bob)];
    const sidA = h.sid(a);
    const hostCount = h.msgs(host).length;
    await h.send(host, { t: "bye", sid: sidA });
    expect(h.last(a)).toEqual({ t: "peer-gone", sid: sidA });
    expect(h.closed.get(a)).toEqual({ code: CloseCode.normal, reason: "peer-gone" });
    expect(h.msgs(host)).toHaveLength(hostCount); // no echo
    expect(h.cf.revoked.sort()).toEqual(["user-1", "user-2"]);
    expect(h.isOpen(b)).toBe(true);
    expect(h.isOpen(host)).toBe(true);
  });

  it("bye for someone else's session is refused", async () => {
    await h.host(hostKey, allowAB());
    const [a, b] = [await h.viewer(alice), await h.viewer(bob)];
    await h.send(a, { t: "bye", sid: h.sid(b) });
    expect(h.last(a)).toEqual({ t: "error", code: "unknown-session", sid: h.sid(b) });
    expect(h.isOpen(b)).toBe(true);
    expect(h.cf.revoked).toEqual([]);
  });

  it("viewer disconnect tells the host and detaches the session's TURN", async () => {
    const host = await h.host(hostKey, allowAB());
    const a = await h.viewer(alice);
    const sid = h.sid(a);
    await h.disconnect(a);
    expect(h.last(host)).toEqual({ t: "peer-gone", sid });
    expect(h.cf.revoked).toEqual([]);
    expect(ledger()).toEqual([detachedNow(alice.fp, ["user-1", "user-2"])]);
    expect(h.core.sessionCount()).toBe(0);
  });

  it("host disconnect ends every session's signaling and detaches their TURN", async () => {
    const host = await h.host(hostKey, allowAB());
    const [a, b] = [await h.viewer(alice), await h.viewer(bob)];
    const [sidA, sidB] = [h.sid(a), h.sid(b)];
    await h.disconnect(host);
    expect(h.last(a)).toEqual({ t: "peer-gone", sid: sidA });
    expect(h.last(b)).toEqual({ t: "peer-gone", sid: sidB });
    expect(h.closed.get(a)?.code).toBe(CloseCode.normal);
    expect(h.closed.get(b)?.code).toBe(CloseCode.normal);
    expect(h.cf.revoked).toEqual([]);
    expect(ledger()).toEqual([detachedNow(alice.fp, ["user-1", "user-2"]), detachedNow(bob.fp, ["user-3", "user-4"])]);
    expect(h.core.sessionCount()).toBe(0);
  });

  it("a failing revoke doesn't break teardown", async () => {
    const host = await h.host(hostKey, allowAB());
    const a = await h.viewer(alice);
    h.cf.revokeStatus = 500;
    await h.send(a, { t: "bye", sid: h.sid(a) });
    expect(h.cf.revoked.sort()).toEqual(["user-1", "user-2"]);
    expect(h.of(host, "peer-gone")).toHaveLength(1);
    expect(h.core.sessionCount()).toBe(0);
  });
});

describe("TURN revocation follows intent, not sockets", () => {
  const spyRevoke = () => vi.spyOn(h.turn, "revoke");

  it("an explicit bye (either side) calls turn.revoke for both usernames at once", async () => {
    const host = await h.host(hostKey, allowAB());
    const [a, b] = [await h.viewer(alice), await h.viewer(bob)];
    const revoke = spyRevoke();
    await h.send(a, { t: "bye", sid: h.sid(a) });
    expect(revoke.mock.calls.map((c) => c[0]).sort()).toEqual(["user-1", "user-2"]);
    await h.send(host, { t: "bye", sid: h.sid(b) });
    expect(revoke.mock.calls.map((c) => c[0]).sort()).toEqual(["user-1", "user-2", "user-3", "user-4"]);
    expect(ledger()).toEqual([]);
  });

  it("removing a viewer from the allowlist calls turn.revoke for both usernames at once", async () => {
    const host = await h.host(hostKey, allowAB());
    const [a, b] = [await h.viewer(alice), await h.viewer(bob)];
    const revoke = spyRevoke();
    await h.send(host, { t: "allow", v: 2, fps: [bob.fp] });
    expect(revoke.mock.calls.map((c) => c[0]).sort()).toEqual(["user-1", "user-2"]);
    expect(h.closed.get(a)).toEqual({ code: CloseCode.forbidden, reason: "not-allowed" });
    expect(h.isOpen(b)).toBe(true);
  });

  it("allowlist removal also revokes sessions whose socket already dropped, even across hibernation", async () => {
    const host = await h.host(hostKey, allowAB());
    const [a, b] = [await h.viewer(alice), await h.viewer(bob)];
    await h.disconnect(a);
    await h.disconnect(b);
    expect(h.cf.revoked).toEqual([]);
    await h.hibernate(); // the ledger lives in storage, not in the core
    const revoke = spyRevoke();
    await h.send(host, { t: "allow", v: 2, fps: [bob.fp] });
    expect(revoke.mock.calls.map((c) => c[0]).sort()).toEqual(["user-1", "user-2"]);
    expect(ledger()).toEqual([detachedNow(bob.fp, ["user-3", "user-4"])]);
    // Nothing left to revoke for alice; an unrelated allow update revokes nothing.
    await h.send(host, { t: "allow", v: 3, fps: [bob.fp] });
    expect(revoke).toHaveBeenCalledTimes(2);
  });

  it("a viewer socket drop (Cloudflare 1001 recycle, NAT timeout) never calls turn.revoke", async () => {
    const host = await h.host(hostKey, allowAB());
    const a = await h.viewer(alice);
    const sid = h.sid(a);
    const revoke = spyRevoke();
    await h.disconnect(a);
    expect(revoke).not.toHaveBeenCalled();
    expect(h.last(host)).toEqual({ t: "peer-gone", sid });

    // The viewer reconnects its signaling and joins again; the old credentials stay valid.
    const again = await h.viewer(alice);
    expect(h.of(again, "welcome")).toHaveLength(1);
    expect(h.sid(again)).not.toBe(sid);
    expect(revoke).not.toHaveBeenCalled();
  });

  it("a host socket drop or a host socket takeover never calls turn.revoke", async () => {
    const first = await h.host(hostKey, allowAB());
    const a = await h.viewer(alice);
    const revoke = spyRevoke();

    const second = await h.host(hostKey); // takeover: first gets 4409
    expect(h.closed.get(first)?.code).toBe(CloseCode.replaced);
    expect(h.last(a)).toEqual({ t: "peer-gone", sid: h.sid(a) });
    expect(revoke).not.toHaveBeenCalled();

    const b = await h.viewer(bob);
    await h.disconnect(second); // plain drop
    expect(h.last(b)).toEqual({ t: "peer-gone", sid: h.sid(b) });
    expect(revoke).not.toHaveBeenCalled();
    expect(ledger().map((d) => d.fp)).toEqual([alice.fp, bob.fp]);
  });

  it("expired ledger entries are pruned, and overflow revokes the oldest", async () => {
    const host = await h.host(hostKey, allowAB());
    const a = await h.viewer(alice);
    await h.disconnect(a);
    h.now += TTL * 1000; // alice's credentials have expired on Cloudflare's side
    const revoke = spyRevoke();
    await h.send(host, { t: "allow", v: 2, fps: [bob.fp] });
    expect(revoke).not.toHaveBeenCalled(); // nothing left to revoke

    const full = Array.from({ length: LIMITS.maxDetached }, (_, i) => detachedNow(bob.fp, [`old-${i}`]));
    h.store.set(DETACHED_KEY, full);
    const b = await h.viewer(bob);
    const [vu, hu] = h.atts.get(b)!.users!;
    await h.disconnect(b);
    expect(revoke.mock.calls.map((c) => c[0])).toEqual(["old-0"]);
    expect(ledger()).toHaveLength(LIMITS.maxDetached);
    expect(ledger().at(-1)).toEqual(detachedNow(bob.fp, [vu!, hu!]));
  });
});

describe("unauthenticated sockets", () => {
  it("at most 8 pending per room; a 9th is admitted and the oldest closed with 1013", () => {
    const ids = Array.from({ length: LIMITS.maxPending }, () => h.connect());
    expect(ids.every((id) => !h.closed.has(id))).toBe(true);
    h.core.accept("ninth");
    expect(h.closed.get(ids[0]!)).toEqual({ code: CloseCode.tryAgain, reason: "too-many-pending" });
    expect(h.last(ids[0]!)).toEqual({ t: "error", code: "too-many-pending" });
    expect(ids.slice(1).every((id) => h.isOpen(id))).toBe(true);
    expect(h.of("ninth", "challenge")).toHaveLength(1);
    expect(h.core.pendingCount()).toBe(LIMITS.maxPending);
  });

  it("authenticated sockets don't count as pending", async () => {
    await h.host(hostKey, allowAB());
    await h.viewer(alice);
    for (let i = 0; i < LIMITS.maxPending; i++) h.connect();
    expect(h.core.pendingCount()).toBe(8);
    expect(h.core.hostId()).toBeDefined();
  });

  it("are closed 4408 by the 3 s sweep", async () => {
    expect(LIMITS.authDeadlineMs).toBe(3_000);
    const host = await h.host(hostKey); // authenticated in time: survives the sweep
    const t0 = h.now;
    const ids = Array.from({ length: LIMITS.maxPending }, () => h.connect());
    h.now = t0 + 2_999;
    h.core.sweepExpired();
    expect(ids.some((id) => h.closed.has(id))).toBe(false);
    expect(h.alarms.at(-1)).toBe(t0 + 3_000);

    h.now = t0 + 3_000;
    h.core.sweepExpired();
    for (const id of ids) {
      expect(h.closed.get(id)).toEqual({ code: CloseCode.authTimeout, reason: "auth-timeout" });
      expect(h.last(id)).toEqual({ t: "error", code: "auth-timeout" });
    }
    expect(h.isOpen(host)).toBe(true);
    expect(h.core.pendingCount()).toBe(0);
  });

  it("accept sweeps expired sockets before evicting anyone", () => {
    const ids = Array.from({ length: LIMITS.maxPending }, () => h.connect());
    h.now += LIMITS.authDeadlineMs;
    h.core.accept("late");
    expect(ids.every((id) => h.closed.get(id)?.code === CloseCode.authTimeout)).toBe(true);
    expect(h.core.pendingCount()).toBe(1);
  });

  it("re-arms the alarm for the next pending deadline", () => {
    const t0 = h.now;
    h.connect();
    h.now = t0 + 1_000;
    h.connect();
    h.now = t0 + 3_000;
    h.core.sweepExpired();
    expect(h.alarms.at(-1)).toBe(t0 + 4_000);
  });
});

describe("hibernation", () => {
  it("rebuilds hosts, sessions, pending challenges, rate windows and allowlist from attachments + storage", async () => {
    const host = await h.host(hostKey, allowAB());
    const [a, b] = [await h.viewer(alice), await h.viewer(bob)];
    const [sidA, sidB] = [h.sid(a), h.sid(b)];
    for (let i = 0; i < 150; i++) await h.send(a, { t: "sig", sid: sidA, kind: "cand", data: i });
    const pending = h.connect();
    const nonce = h.challenge(pending).nonce;
    const before = structuredClone([...h.atts.entries()]);

    await h.hibernate();
    expect([...h.atts.entries()]).toEqual(before); // reconcile left a healthy room alone
    expect(h.core.hostId()).toBe(host);
    expect(h.core.sessionCount()).toBe(2);
    expect(h.core.pendingCount()).toBe(1);

    // Forwarding still pairs the right sockets.
    await h.send(host, { t: "sig", sid: sidB, kind: "cand", data: "to-b" });
    expect(h.last(b)).toEqual({ t: "sig", sid: sidB, kind: "cand", data: "to-b" });
    await h.send(a, { t: "sig", sid: sidA, kind: "eoc" });
    expect(h.last(host)).toEqual({ t: "sig", sid: sidA, kind: "eoc" });

    // The rate window survived: 150 + 1 sent, 49 left.
    for (let i = 0; i < 49; i++) await h.send(a, { t: "sig", sid: sidA, kind: "cand", data: i });
    expect(h.isOpen(a)).toBe(true);
    await h.send(a, { t: "sig", sid: sidA, kind: "cand", data: "201st" });
    expect(h.closed.get(a)?.code).toBe(CloseCode.rateLimited);

    // The allowlist version came back from storage.
    await h.send(host, { t: "allow", v: 1, fps: [] });
    expect(h.last(host)).toEqual({ t: "error", code: "allow-rollback", v: 1 });

    // The pending socket's challenge survived and still authenticates (once).
    expect(h.atts.get(pending)!.nonce).toBe(nonce);
    await h.hello(pending, hostKey, "host");
    expect(h.last(pending)).toEqual({ t: "ready", v: 1 });
    expect(h.closed.get(host)?.code).toBe(CloseCode.replaced);

  });

  it("a hibernated pending socket still times out at its original deadline", async () => {
    const id = h.connect();
    const t0 = h.now;
    h.now += 1_000;
    await h.hibernate();
    expect(h.isOpen(id)).toBe(true);
    h.now = t0 + LIMITS.authDeadlineMs;
    h.core.sweepExpired();
    expect(h.closed.get(id)?.code).toBe(CloseCode.authTimeout);
  });

  it("reconciles sessions whose host vanished and interrupted joins", async () => {
    await h.host(hostKey, allowAB());
    const a = await h.viewer(alice);
    const sidA = h.sid(a);
    // Simulate a crash mid-teardown: the host's attachment is gone, the viewer's isn't.
    h.atts.delete(h.core.hostId()!);
    // ...and a viewer that authenticated but never got its welcome.
    h.atts.set("orphan", { id: "orphan", room: h.room, at: h.now, role: "viewer", fp: bob.fp, rw: h.now, rc: 0 });
    await h.hibernate();
    expect(h.last(a)).toEqual({ t: "peer-gone", sid: sidA });
    expect(h.closed.get(a)?.code).toBe(CloseCode.normal);
    expect(h.closed.get("orphan")?.code).toBe(CloseCode.internal);
    expect(h.cf.revoked).toEqual([]); // the host socket dropped: detach, don't revoke
    expect(ledger()).toEqual([detachedNow(alice.fp, ["user-1", "user-2"])]);
    expect(h.core.sessionCount()).toBe(0);
  });
});

describe("misc", () => {
  it("unknown message types from authenticated sockets get an error, not a close", async () => {
    const host = await h.host(hostKey);
    await h.send(host, { t: "future-thing" });
    expect(h.last(host)).toEqual({ t: "error", code: "unknown-type" });
    expect(h.isOpen(host)).toBe(true);
  });

  it("events for unknown sockets are ignored", async () => {
    await h.core.onMessage("nobody", "{}");
    await h.core.onClose("nobody");
    expect(h.sent.size).toBe(0);
  });
});
