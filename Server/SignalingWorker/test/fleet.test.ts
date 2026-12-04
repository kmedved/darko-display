// Fleet enrollment (ALLOWED_HOST_FPS): only enrolled Host keys may open a room, so a stranger
// who finds the Worker URL can't host, allowlist itself and spend the operator's TURN.

import { beforeEach, describe, expect, it } from "vitest";
import { CloseCode, DETACHED_KEY } from "../src/core";
import { type HostPolicy, hostAllowed, hostPolicy, parseHostFps } from "../src/fleet";
import { Harness, type Key, enrolled, newKey } from "./helpers";

let hostKey: Key;
let alice: Key; // a viewer
let mallory: Key; // a stranger's self-made Host key
let other: Key; // a second enrolled fleet Host

beforeEach(async () => {
  [hostKey, alice, mallory, other] = await Promise.all([newKey(), newKey(), newKey(), newKey()]);
});

/** The policy and everything it logged. */
function policy(env: { ALLOWED_HOST_FPS?: string; ALLOW_ANY_HOST?: string }): { p: HostPolicy; logs: string[] } {
  const logs: string[] = [];
  return { p: hostPolicy(env, (m) => void logs.push(m)), logs };
}

/** A Host refused by enrollment: error, 4403, nothing stored, minted or revoked, no host. */
function expectRefused(h: Harness, id: string): void {
  expect(h.last(id)).toEqual({ t: "error", code: "not-allowed" });
  expect(h.closed.get(id)).toEqual({ code: CloseCode.forbidden, reason: "not-allowed" });
  expect(h.of(id, "ready")).toEqual([]);
  expect(h.core.hostId()).toBeUndefined();
  expect(h.store.size).toBe(0);
  expect(h.cf.calls).toEqual([]);
}

describe("ALLOWED_HOST_FPS parsing", () => {
  it("splits on commas and any whitespace, trims, lowercases and deduplicates", () => {
    const a = "ab".repeat(32);
    const b = "0123456789abcdef".repeat(4);
    const raw = `  ${a.toUpperCase()},${b}\n\t${a} ,, ${b.toUpperCase()}\r\n`;
    expect(parseHostFps(raw)).toEqual({ fps: new Set([a, b]), malformed: 0 });
  });

  it("drops malformed entries and keeps the valid ones", () => {
    const a = "cd".repeat(32);
    const bad = [
      "ab".repeat(31) + "a", // 63 digits
      "ab".repeat(32) + "a", // 65 digits
      "g" + "a".repeat(63), // not hex
      "0x" + "a".repeat(62), // prefixed
      "ab:".repeat(31) + "ab", // colon-separated
      "ga1qz8fw3k5", // a key string, not a key ID
    ];
    expect(parseHostFps([...bad, a].join(","))).toEqual({ fps: new Set([a]), malformed: bad.length });
  });

  it("treats missing, empty and separator-only values as no key IDs", () => {
    for (const raw of [undefined, "", "   ", "\n\t\r ", " , ,, \n"]) {
      expect(parseHostFps(raw), JSON.stringify(raw)).toEqual({ fps: new Set(), malformed: 0 });
    }
  });
});

describe("hostPolicy (env → HostPolicy)", () => {
  it("fails closed when ALLOWED_HOST_FPS has no valid key ID, and says so", () => {
    for (const env of [
      {},
      { ALLOWED_HOST_FPS: "" },
      { ALLOWED_HOST_FPS: " \n\t " },
      { ALLOWED_HOST_FPS: "not-a-key, 1234" },
      // Only the exact string "1" opts in.
      { ALLOW_ANY_HOST: "" },
      { ALLOW_ANY_HOST: "0" },
      { ALLOW_ANY_HOST: "true" },
      { ALLOW_ANY_HOST: "yes" },
      { ALLOW_ANY_HOST: " 1" },
      { ALLOW_ANY_HOST: "1 " },
    ]) {
      const { p, logs } = policy(env);
      expect(p, JSON.stringify(env)).toEqual({ kind: "none" });
      expect(logs.at(-1)).toMatch(/ALLOWED_HOST_FPS has no valid Host key IDs.*wrangler secret put ALLOWED_HOST_FPS/);
      expect(hostAllowed(p, hostKey.fp)).toBe(false);
    }
  });

  it("enrolls exactly the listed keys, logging dropped entries", () => {
    const { p, logs } = policy({ ALLOWED_HOST_FPS: `${hostKey.fp.toUpperCase()}, junk\n${other.fp}` });
    expect(p).toEqual({ kind: "enrolled", fps: new Set([hostKey.fp, other.fp]) });
    expect(logs).toEqual(["ALLOWED_HOST_FPS: ignored 1 malformed entry (want 64 hex digits each)"]);
    expect([hostKey, other, mallory].map((k) => hostAllowed(p, k.fp))).toEqual([true, true, false]);
  });

  it("ALLOW_ANY_HOST=1 admits any key only while the list is empty", () => {
    const any = policy({ ALLOW_ANY_HOST: "1" });
    expect(any.p).toEqual({ kind: "any" });
    expect(any.logs).toEqual([expect.stringMatching(/ALLOW_ANY_HOST=1: any key may host.*Local development only/)]);
    expect(hostAllowed(any.p, mallory.fp)).toBe(true);

    // A configured list always wins: a stray ALLOW_ANY_HOST can't open a real deployment.
    const both = policy({ ALLOWED_HOST_FPS: hostKey.fp, ALLOW_ANY_HOST: "1" });
    expect(both.p).toEqual({ kind: "enrolled", fps: new Set([hostKey.fp]) });
    expect(both.logs).toEqual(["ALLOW_ANY_HOST=1 ignored: ALLOWED_HOST_FPS is set"]);
    expect(hostAllowed(both.p, mallory.fp)).toBe(false);
  });
});

describe("RoomCore enforces the Host policy", () => {
  it("fails closed: with no valid ALLOWED_HOST_FPS a valid room owner is refused and nothing is minted", async () => {
    for (const env of [{}, { ALLOWED_HOST_FPS: "" }, { ALLOWED_HOST_FPS: "  \n\t, " }, { ALLOWED_HOST_FPS: "zz" }]) {
      const h = new Harness(hostKey.room, policy(env).p);
      const id = await h.host(hostKey, { v: 1, fps: [alice.fp] }); // the allow after a refused hello is dropped
      expectRefused(h, id);
      expect(h.logs).toEqual([`host not enrolled, refused: ${hostKey.fp} (ALLOWED_HOST_FPS is empty)`]);

      // So no viewer can ever get TURN here (no host ever stored an allowlist).
      const v = await h.viewer(alice);
      expect(h.last(v)).toEqual({ t: "error", code: "not-allowed" });
      expect(h.closed.get(v)?.code).toBe(CloseCode.forbidden);
      expect(h.store.size).toBe(0);
      expect(h.cf.calls).toEqual([]);
    }
  });

  it("admits an enrolled host and refuses a stranger's key in its own room", async () => {
    const fleet = enrolled(hostKey, other);
    const h = new Harness(hostKey.room, fleet);
    const id = await h.host(hostKey);
    expect(h.last(id)).toEqual({ t: "ready", v: 0 });
    expect(h.core.hostId()).toBe(id);

    // Mallory's room really is Mallory's (valid signature, roomFor(mallory) == room), but
    // her key isn't enrolled: refused before she can publish an allowlist or anyone mints.
    const hm = new Harness(mallory.room, fleet);
    const m = await hm.host(mallory, { v: 1, fps: [alice.fp] });
    expectRefused(hm, m);
    expect(hm.logs).toEqual([`host not enrolled, refused: ${mallory.fp} (not in ALLOWED_HOST_FPS)`]);
    const v = await hm.viewer(alice);
    expect(hm.last(v)).toEqual({ t: "error", code: "not-allowed" });
    expect(hm.cf.calls).toEqual([]);
  });

  it("an un-enrolled key can't take over a live enrolled host or touch its sessions", async () => {
    const h = new Harness(hostKey.room, enrolled(hostKey));
    const host = await h.host(hostKey, { v: 1, fps: [alice.fp] });
    const a = await h.viewer(alice);
    const sid = h.sid(a);
    const store = structuredClone([...h.store.entries()]);
    const calls = h.cf.calls.length;

    const m = h.connect();
    await h.hello(m, mallory, "host");
    expect(h.last(m)).toEqual({ t: "error", code: "not-allowed" });
    expect(h.closed.get(m)).toEqual({ code: CloseCode.forbidden, reason: "not-allowed" });

    expect(h.core.hostId()).toBe(host);
    expect(h.isOpen(host) && h.isOpen(a)).toBe(true);
    expect(h.of(host, "error")).toEqual([]);
    expect([...h.store.entries()]).toEqual(store);
    expect(h.cf.calls).toHaveLength(calls); // no mint, no revoke
    await h.send(a, { t: "sig", sid, kind: "cand", data: "still-paired" });
    expect(h.last(host)).toEqual({ t: "sig", sid, kind: "cand", data: "still-paired" });
  });

  it("a hibernated host the policy no longer admits is cut off on wake, its sessions' TURN revoked", async () => {
    const h = new Harness(hostKey.room, enrolled(hostKey));
    const host = await h.host(hostKey, { v: 1, fps: [alice.fp] });
    const a = await h.viewer(alice);
    const sid = h.sid(a);

    h.hosts = enrolled(other); // ALLOWED_HOST_FPS changed (a redeploy)
    await h.hibernate();
    expect(h.last(host)).toEqual({ t: "error", code: "not-allowed" });
    expect(h.closed.get(host)).toEqual({ code: CloseCode.forbidden, reason: "not-allowed" });
    expect(h.last(a)).toEqual({ t: "peer-gone", sid });
    expect(h.closed.get(a)?.code).toBe(CloseCode.normal);
    expect(h.cf.revoked).toEqual(["user-1", "user-2"]);
    expect(h.store.get(DETACHED_KEY) ?? []).toEqual([]);
    expect(h.core.hostId()).toBeUndefined();

    // And it can't come back.
    const again = await h.host(hostKey);
    expect(h.last(again)).toEqual({ t: "error", code: "not-allowed" });
  });

  it("ALLOW_ANY_HOST=1 (local dev) lets any key host and mint; a configured list overrides it", async () => {
    const dev = new Harness(mallory.room, policy({ ALLOW_ANY_HOST: "1" }).p);
    const m = await dev.host(mallory, { v: 1, fps: [alice.fp] });
    expect(dev.of(m, "ready")).toEqual([{ t: "ready", v: 0 }]);
    const v = await dev.viewer(alice);
    expect(dev.of(v, "welcome")).toHaveLength(1);
    expect(dev.cf.mints).toHaveLength(2);

    const prod = new Harness(mallory.room, policy({ ALLOWED_HOST_FPS: hostKey.fp, ALLOW_ANY_HOST: "1" }).p);
    expectRefused(prod, await prod.host(mallory));
  });
});
