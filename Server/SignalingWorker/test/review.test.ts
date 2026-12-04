// The review's repros (R1–R6), turned around: each now pins the fix.
import { beforeEach, describe, expect, it } from "vitest";
import { hex } from "../src/auth";
import { CloseCode, DETACHED_KEY, LIMITS } from "../src/core";
import type { Env } from "../src/env";
import worker from "../src/index";
import { type Key, Harness, enrolled, newKey, until } from "./helpers";

let host: Key;
let viewer: Key;
let stranger: Key;
beforeEach(async () => {
  [host, viewer, stranger] = await Promise.all([newKey(), newKey(), newKey()]);
});

const fakeFp = (i: number) => hex(new Uint8Array(32).fill(i));
const utf8 = new TextEncoder();
/** Exactly what RelayHost posts: sorted keys, v = ms clock. */
const allowFrame = (fps: string[], v = 1_764_831_600_000 + fps.length) => JSON.stringify({ fps, t: "allow", v });

describe("R1: a full allowlist fits its frame", () => {
  it("an authenticated Host may publish all 256 keys (past 4096 bytes); a viewer can't send that much", async () => {
    const h = new Harness(host.room, enrolled(host));
    const id = await h.host(host);
    const all = Array.from({ length: LIMITS.maxAllow }, (_, i) => fakeFp(i + 1)).sort();
    expect(allowFrame(all.slice(0, 61)).length).toBeGreaterThan(LIMITS.maxMessageBytes); // the old cut-off
    const full = allowFrame(all);
    expect(full.length).toBeLessThanOrEqual(LIMITS.maxAllowBytes);
    await h.send(id, full);
    expect(h.last(id)).toEqual({ t: "allow-ok", v: 1_764_831_600_000 + 256 });
    expect(h.isOpen(id)).toBe(true);
    expect(h.store.get("allow")).toEqual({ v: 1_764_831_600_000 + 256, fps: all });

    // The list is enforced as published: this viewer isn't among the 256.
    const v = await h.viewer(viewer);
    expect(h.closed.get(v)?.code).toBe(CloseCode.forbidden);
  });

  it("only `allow` gets the larger cap, and only from a Host; everything is still bounded", async () => {
    const h = new Harness(host.room, enrolled(host));
    const id = await h.host(host, { v: 1, fps: [viewer.fp] });
    const v = await h.viewer(viewer);
    const sid = h.sid(v);

    // A host's `sig` over 4096 bytes: too big, however small next to the allow cap.
    const sig = (data: string) => JSON.stringify({ t: "sig", sid, kind: "cand", data });
    await h.send(id, sig("x".repeat(LIMITS.maxMessageBytes)));
    expect(h.closed.get(id)).toEqual({ code: CloseCode.tooBig, reason: "too-big" });

    // An allow frame past 24 KB: too big (the 256-key check never runs).
    const h2 = new Harness(host.room, enrolled(host));
    const id2 = await h2.host(host);
    const padded = JSON.stringify({ t: "allow", v: 2, fps: [], pad: "x".repeat(LIMITS.maxAllowBytes) });
    await h2.send(id2, padded);
    expect(h2.closed.get(id2)).toEqual({ code: CloseCode.tooBig, reason: "too-big" });

    // A viewer sending a 5 KB `allow` is cut at 4096 bytes, before the forbidden check.
    const h3 = new Harness(host.room, enrolled(host));
    await h3.host(host, { v: 1, fps: [viewer.fp] });
    const v3 = await h3.viewer(viewer);
    await h3.send(v3, allowFrame(Array.from({ length: 70 }, (_, i) => fakeFp(i + 1))));
    expect(h3.closed.get(v3)).toEqual({ code: CloseCode.tooBig, reason: "too-big" });

    // An unauthenticated socket too.
    const p = h3.connect();
    await h3.send(p, allowFrame(Array.from({ length: 70 }, (_, i) => fakeFp(i + 1))));
    expect(h3.closed.get(p)).toEqual({ code: CloseCode.tooBig, reason: "too-big" });
  });
});

describe("R2: no host presence oracle", () => {
  it("a key the Host never approved hears not-allowed whether or not the Host is online", async () => {
    const h = new Harness(host.room, enrolled(host));
    const before = await h.viewer(stranger); // no host has ever connected
    const hostId = await h.host(host, { v: 1, fps: [viewer.fp] });
    const online = await h.viewer(stranger);
    await h.disconnect(hostId);
    const offline = await h.viewer(stranger);
    for (const id of [before, online, offline]) {
      expect(h.msgs(id).map((m) => m.t)).toEqual(["challenge", "error"]);
      expect(h.closed.get(id)).toEqual({ code: CloseCode.forbidden, reason: "not-allowed" });
    }
    // The approved viewer still learns the Host is away.
    const approved = await h.viewer(viewer);
    expect(h.closed.get(approved)?.code).toBe(CloseCode.hostOffline);
    expect(h.cf.mints).toHaveLength(0);
  });
});

describe("R3: no pending-socket lockout", () => {
  it("8 silent sockets reopened every second never keep the Host out of its own room", async () => {
    const h = new Harness(host.room, enrolled(host));
    let readies = 0;
    let evicted = 0;
    // 60 s of an attacker that only ever opens sockets (no key, no message), 8 at a time.
    for (let t = 0; t < 60_000; t += 1_000) {
      h.now += 1_000;
      h.core.sweepExpired(); // the alarm
      const squat = Array.from({ length: LIMITS.maxPending }, () => h.connect());
      expect(h.core.pendingCount()).toBe(LIMITS.maxPending);
      // The Host (re)connecting, e.g. after a network change: admitted and authenticated.
      const id = h.connect();
      await h.hello(id, host, "host");
      if (h.last(id)?.t === "ready") readies++;
      evicted += squat.filter((s) => h.closed.get(s)?.code === CloseCode.tryAgain).length;
      expect(h.core.pendingCount()).toBeLessThanOrEqual(LIMITS.maxPending);
    }
    expect(readies).toBe(60);
    expect(evicted).toBeGreaterThan(0);
    expect(h.core.hostId()).toBeDefined();
  });

  it("evicts silent sockets before one whose hello is being verified", async () => {
    const h = new Harness(host.room, enrolled(host));
    const id = h.connect();
    const msg = await h.helloMessage(id, host, "host");
    const hello = h.send(id, msg); // runs up to the signature check's await: the nonce is consumed
    const squat = Array.from({ length: LIMITS.maxPending }, () => h.connect());
    await hello;
    expect(h.last(id)).toEqual({ t: "ready", v: 0 });
    expect(h.closed.get(squat[0]!)).toEqual({ code: CloseCode.tryAgain, reason: "too-many-pending" });
    expect(squat.slice(1).every((s) => h.isOpen(s))).toBe(true);
  });
});

describe("R4: the edge router wakes only enrolled rooms", () => {
  it("random room ids never reach ROOMS.get(...).fetch; the enrolled one does", async () => {
    const woken: string[] = [];
    const env = {
      ALLOWED_HOST_FPS: host.fp,
      ROOMS: {
        idFromName: (name: string) => ({ name }),
        get: (id: { name: string }) => ({
          fetch: async () => {
            woken.push(id.name);
            return new Response("do");
          },
        }),
      },
    } as unknown as Env;
    type Incoming = Parameters<typeof worker.fetch>[0];
    const upgrade = (room: string) =>
      worker.fetch(new Request(`https://relay.example/v1/rooms/${room}/ws`, { headers: { Upgrade: "websocket" } }) as Incoming, env);
    for (let i = 0; i < 5; i++) {
      const res = await upgrade(hex(crypto.getRandomValues(new Uint8Array(32))));
      expect(res.status).toBe(404);
    }
    expect((await upgrade(stranger.room)).status).toBe(404); // a real key, just not enrolled
    expect(woken).toEqual([]);
    expect(await (await upgrade(host.room)).text()).toBe("do");
    expect(woken).toEqual([host.room]);
  });
});

describe("R5: hello.dev is counted in UTF-8 bytes, as the Swift client cuts it", () => {
  it("a 30-grapheme name of ZWJ emoji is a bad-request; 64 bytes of the same pass", async () => {
    const h = new Harness(host.room, enrolled(host));
    const family = "👨‍👩‍👧‍👦"; // one Swift Character, 25 UTF-8 bytes
    const id = h.connect();
    await h.hello(id, host, "host", { dev: family.repeat(30) });
    expect(h.closed.get(id)).toEqual({ code: CloseCode.badRequest, reason: "bad-request" });

    // What SignalingMessage.Hello.signed sends for that name: whole Characters up to 64 bytes.
    const cut = family.repeat(2);
    expect(utf8.encode(cut).length).toBe(50);
    const ok = h.connect();
    await h.hello(ok, host, "host", { dev: cut });
    expect(h.last(ok)).toEqual({ t: "ready", v: 0 });
    expect(h.atts.get(ok)?.dev).toBe(cut);

    // 64 bytes pass, 65 don't, whatever the UTF-16 length.
    const euro63 = "€".repeat(21); // 63 bytes, 21 UTF-16 units
    for (const [dev, good] of [
      [`${euro63}x`, true],
      [`${euro63}xy`, false],
      ["é".repeat(33), false], // 66 bytes, 33 units
    ] as const) {
      const s = h.connect();
      await h.hello(s, viewer, "viewer", { dev });
      expect(h.closed.get(s)?.code === CloseCode.badRequest, dev).toBe(!good);
    }
  });
});

describe("R6: retiring a Host revokes everything its room handed out", () => {
  it("credentials already detached are revoked when the Host leaves ALLOWED_HOST_FPS", async () => {
    const h = new Harness(host.room, enrolled(host));
    const hid = await h.host(host, { v: 1, fps: [viewer.fp] });
    const vid = await h.viewer(viewer);
    await until(() => h.of(vid, "welcome").length === 1);
    await h.disconnect(vid); // signaling drop: detached, by design
    const [detached] = h.store.get(DETACHED_KEY) as { users: string[] }[];
    expect(detached!.users).toHaveLength(2);
    const live = await h.viewer(viewer); // a second session, still live
    const liveUsers = h.atts.get(live)!.users!;

    h.hosts = enrolled(stranger); // the operator retires this Host
    await h.hibernate();
    expect(h.closed.get(hid)?.code).toBe(CloseCode.forbidden);
    expect(h.closed.get(live)?.code).toBe(CloseCode.normal);
    expect(h.cf.revoked.sort()).toEqual([...detached!.users, ...liveUsers].sort());
    expect(h.store.get(DETACHED_KEY)).toEqual([]);
  });

  it("a Host still enrolled keeps its detached ledger across a wake", async () => {
    const h = new Harness(host.room, enrolled(host));
    await h.host(host, { v: 1, fps: [viewer.fp] });
    const vid = await h.viewer(viewer);
    await h.disconnect(vid);
    await h.hibernate();
    expect(h.cf.revoked).toEqual([]);
    expect(h.store.get(DETACHED_KEY)).toHaveLength(1);
  });
});
