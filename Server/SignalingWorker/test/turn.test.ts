import { describe, expect, it } from "vitest";
import { CloudflareTurn, TURN_API, canonicalIceUrl, keepIceUrl, normalizeIceServers, parseTtl } from "../src/turn";
import { FakeCloudflare } from "./helpers";

const KEPT = [
  "stun:stun.cloudflare.com:3478",
  "turn:turn.cloudflare.com:3478?transport=udp",
  "turn:turn.cloudflare.com:3478?transport=tcp",
  "turns:turn.cloudflare.com:5349?transport=tcp",
  "turns:turn.cloudflare.com:443?transport=tcp",
];

describe("ICE URL filter", () => {
  it("keeps exactly the five DarkoICE endpoints", () => {
    for (const u of KEPT) expect(keepIceUrl(u), u).toBe(true);
    for (const u of [
      "stun:stun.cloudflare.com:53",
      "turn:turn.cloudflare.com:53?transport=udp",
      "turn:turn.cloudflare.com:80?transport=tcp",
      "turns:turn.cloudflare.com:443?transport=udp",
      "stun:stun.cloudflare.com:3478?transport=udp",
      "http://turn.cloudflare.com:3478",
      "turn:turn.cloudflare.com:3478?transport=udp&x=1",
    ]) {
      expect(keepIceUrl(u), u).toBe(false);
    }
  });

  it("keeps RFC 7065 default-transport URIs (turn: → udp, turns: → tcp), spelled out", () => {
    for (const [url, canonical] of [
      ["turn:turn.cloudflare.com:3478", "turn:turn.cloudflare.com:3478?transport=udp"],
      ["turns:turn.cloudflare.com:443", "turns:turn.cloudflare.com:443?transport=tcp"],
      ["turns:turn.cloudflare.com:5349", "turns:turn.cloudflare.com:5349?transport=tcp"],
      ["turn:[2606:4700::1]:3478", "turn:[2606:4700::1]:3478?transport=udp"],
    ] as const) {
      expect(keepIceUrl(url), url).toBe(true);
      expect(canonicalIceUrl(url), url).toBe(canonical);
    }
    for (const u of KEPT) expect(canonicalIceUrl(u), u).toBe(u); // explicit URLs pass through as is
    // The :53 / :80 alternates stay dropped with or without a transport.
    for (const u of [
      "turn:turn.cloudflare.com:53",
      "turns:turn.cloudflare.com:53",
      "stun:stun.cloudflare.com:53",
      "turn:turn.cloudflare.com:80",
      "turns:turn.cloudflare.com:3478", // turns: defaults to tcp; 3478 is kept only as turn:
    ]) {
      expect(keepIceUrl(u), u).toBe(false);
    }
  });

  it("keeps RFC 7064 / 7065 default-port URIs (stun:/turn: → 3478, turns: → 5349), spelled out", () => {
    for (const [url, canonical] of [
      ["stun:stun.cloudflare.com", "stun:stun.cloudflare.com:3478"],
      ["turn:turn.cloudflare.com", "turn:turn.cloudflare.com:3478?transport=udp"],
      ["turn:turn.cloudflare.com?transport=udp", "turn:turn.cloudflare.com:3478?transport=udp"],
      ["turn:turn.cloudflare.com?transport=tcp", "turn:turn.cloudflare.com:3478?transport=tcp"],
      ["turns:turn.cloudflare.com", "turns:turn.cloudflare.com:5349?transport=tcp"],
      ["turns:turn.cloudflare.com?transport=tcp", "turns:turn.cloudflare.com:5349?transport=tcp"],
      ["turn:203.0.113.7", "turn:203.0.113.7:3478?transport=udp"],
    ] as const) {
      expect(keepIceUrl(url), url).toBe(true);
      expect(canonicalIceUrl(url), url).toBe(canonical);
    }
    for (const u of [
      "turns:turn.cloudflare.com?transport=udp", // DTLS: not one of DarkoICE's endpoints
      "stun:stun.cloudflare.com?transport=udp",
      "turn:turn.cloudflare.com:", // an empty port isn't the default
      "turn:turn.cloudflare.com:?transport=udp",
      "stuns:stun.cloudflare.com",
    ]) {
      expect(keepIceUrl(u), u).toBe(false);
    }
  });

  it("keeps bracketed IPv6 literals, with or without a port or transport", () => {
    for (const [url, canonical] of [
      ["turn:[2001:db8::1]:3478?transport=udp", "turn:[2001:db8::1]:3478?transport=udp"],
      ["turn:[2001:db8::1]:3478?transport=tcp", "turn:[2001:db8::1]:3478?transport=tcp"],
      ["turn:[2001:db8::1]:3478", "turn:[2001:db8::1]:3478?transport=udp"],
      ["turn:[2001:db8::1]", "turn:[2001:db8::1]:3478?transport=udp"],
      ["turn:[2001:db8::1]?transport=tcp", "turn:[2001:db8::1]:3478?transport=tcp"],
      ["turns:[2001:db8::1]?transport=tcp", "turns:[2001:db8::1]:5349?transport=tcp"],
      ["turns:[2001:db8::1]", "turns:[2001:db8::1]:5349?transport=tcp"],
      ["turns:[2001:DB8::1]:443?transport=tcp", "turns:[2001:DB8::1]:443?transport=tcp"],
      ["turns:[2001:db8::1]:443", "turns:[2001:db8::1]:443?transport=tcp"],
      ["stun:[2001:db8::1]", "stun:[2001:db8::1]:3478"],
      ["stun:[::1]:3478", "stun:[::1]:3478"],
      ["turn:[::ffff:192.0.2.1]", "turn:[::ffff:192.0.2.1]:3478?transport=udp"],
    ] as const) {
      expect(keepIceUrl(url), url).toBe(true);
      expect(canonicalIceUrl(url), url).toBe(canonical);
    }
    for (const u of [
      "turn:[2001:db8::1]:53?transport=udp",
      "turn:[2001:db8::1]:53",
      "turn:[2001:db8::1]:80?transport=tcp",
      "stun:[2001:db8::1]:53",
      "turns:[2001:db8::1]:3478",
      "turn:2001:db8::1:3478", // unbracketed IPv6: the port would be ambiguous
      "turn:2001:db8::1",
      "turn:[2001:db8::1:3478",
      "turn:[2001:db8::1]3478",
      "turn:[192.0.2.1]:3478", // brackets are for IPv6 only
      "turn:[]:3478",
    ]) {
      expect(keepIceUrl(u), u).toBe(false);
    }
  });

  it("still drops the :53 / :80 alternates when the port is explicit", () => {
    for (const u of [
      "stun:stun.cloudflare.com:53",
      "turn:turn.cloudflare.com:53",
      "turn:turn.cloudflare.com:53?transport=udp",
      "turn:turn.cloudflare.com:53?transport=tcp",
      "turn:turn.cloudflare.com:80",
      "turn:turn.cloudflare.com:80?transport=tcp",
      "turns:turn.cloudflare.com:53?transport=tcp",
      "turns:turn.cloudflare.com:80?transport=tcp",
    ]) {
      expect(canonicalIceUrl(u), u).toBeNull();
    }
  });

  it("dedupes default-port URIs against their explicit spelling", () => {
    const out = normalizeIceServers({
      iceServers: [
        {
          urls: [
            "stun:stun.cloudflare.com",
            "stun:stun.cloudflare.com:3478",
            "turn:turn.cloudflare.com",
            "turn:turn.cloudflare.com:3478?transport=udp",
            "turn:turn.cloudflare.com?transport=tcp",
            "turns:turn.cloudflare.com",
            "turns:turn.cloudflare.com:5349?transport=tcp",
            "turn:turn.cloudflare.com:53?transport=udp",
            "turn:turn.cloudflare.com:80?transport=tcp",
            "turns:turn.cloudflare.com:443",
            "turns:[2001:db8::1]?transport=tcp",
          ],
          username: "u",
          credential: "c",
        },
      ],
    });
    expect(out.iceServers).toEqual([
      { urls: [...KEPT, "turns:[2001:db8::1]:5349?transport=tcp"], username: "u", credential: "c" },
    ]);
  });

  it("normalizes default-transport URIs and dedupes them against their explicit spelling", () => {
    const out = normalizeIceServers({
      iceServers: [
        {
          urls: [
            "stun:stun.cloudflare.com:3478",
            "turn:turn.cloudflare.com:3478",
            "turn:turn.cloudflare.com:3478?transport=udp",
            "turn:turn.cloudflare.com:3478?transport=tcp",
            "turns:turn.cloudflare.com:5349",
            "turn:turn.cloudflare.com:53",
            "turns:turn.cloudflare.com:443",
          ],
          username: "u",
          credential: "c",
        },
      ],
    });
    expect(out.iceServers).toEqual([{ urls: KEPT, username: "u", credential: "c" }]);
  });

  it("normalizes the generate-ice-servers shape, dropping :53 and :80 alternates", () => {
    const out = normalizeIceServers({
      iceServers: [
        { urls: ["stun:stun.cloudflare.com:3478", "stun:stun.cloudflare.com:53"] },
        {
          urls: [
            "turn:turn.cloudflare.com:3478?transport=udp",
            "turn:turn.cloudflare.com:3478?transport=tcp",
            "turns:turn.cloudflare.com:5349?transport=tcp",
            "turn:turn.cloudflare.com:53?transport=udp",
            "turn:turn.cloudflare.com:80?transport=tcp",
            "turns:turn.cloudflare.com:443?transport=tcp",
          ],
          username: "u",
          credential: "c",
        },
      ],
    });
    expect(out).toEqual({
      username: "u",
      iceServers: [
        {
          urls: [
            "stun:stun.cloudflare.com:3478",
            "turn:turn.cloudflare.com:3478?transport=udp",
            "turn:turn.cloudflare.com:3478?transport=tcp",
            "turns:turn.cloudflare.com:5349?transport=tcp",
            "turns:turn.cloudflare.com:443?transport=tcp",
          ],
          username: "u",
          credential: "c",
        },
      ],
    });
  });

  it("normalizes the legacy generate shape (object, string urls allowed)", () => {
    const out = normalizeIceServers({
      iceServers: { urls: [...KEPT, "turn:turn.cloudflare.com:53?transport=udp", KEPT[0]], username: "u", credential: "c" },
    });
    expect(out.iceServers).toEqual([{ urls: KEPT, username: "u", credential: "c" }]);
    const single = normalizeIceServers({ iceServers: [{ urls: KEPT[1], username: "u", credential: "c" }] });
    expect(single.iceServers[0]!.urls).toEqual([KEPT[1]]);
  });

  it("rejects responses it can't use", () => {
    const turn = { urls: [KEPT[1]], username: "u", credential: "c" };
    for (const body of [
      null,
      {},
      { iceServers: 5 },
      { iceServers: [null] },
      { iceServers: [{ username: "u", credential: "c" }] },
      { iceServers: [{ urls: [KEPT[0]] }] }, // no credential
      { iceServers: [{ urls: [KEPT[1]], username: "u" }] },
      { iceServers: [{ urls: [KEPT[1]], username: "", credential: "c" }] },
      { iceServers: [turn, { ...turn, username: "v" }] }, // two credentials
      { iceServers: [{ urls: ["turn:turn.cloudflare.com:53?transport=udp", KEPT[0]], username: "u", credential: "c" }] },
    ]) {
      expect(() => normalizeIceServers(body), JSON.stringify(body)).toThrow();
    }
  });
});

describe("CloudflareTurn", () => {
  it("mints via generate-ice-servers with a Bearer token, ttl and customIdentifier", async () => {
    const cf = new FakeCloudflare();
    const cred = await new CloudflareTurn("kid", "tok", cf.fetch).mint(43_200, "room:sid");
    expect(cf.calls).toEqual([
      {
        url: `${TURN_API}/kid/credentials/generate-ice-servers`,
        method: "POST",
        auth: "Bearer tok",
        body: { ttl: 43_200, customIdentifier: "room:sid" },
      },
    ]);
    expect(cred.username).toBe("user-1");
    expect(cred.iceServers[0]!.urls.some((u) => /:(53|80)(\?|$)/.test(u))).toBe(false);
  });

  for (const status of [404, 405]) {
    it(`falls back to /credentials/generate on ${status}`, async () => {
      const cf = new FakeCloudflare();
      cf.modernStatus = status;
      const cred = await new CloudflareTurn("kid", "tok", cf.fetch).mint(600, "x:y");
      expect(cf.calls.map((c) => c.url)).toEqual([
        `${TURN_API}/kid/credentials/generate-ice-servers`,
        `${TURN_API}/kid/credentials/generate`,
      ]);
      expect(cf.calls[1]!.body).toEqual({ ttl: 600, customIdentifier: "x:y" });
      expect(cf.calls[1]!.auth).toBe("Bearer tok");
      expect(cred.username).toBe("legacy-1");
      expect(cred.iceServers[0]!.urls).toEqual(KEPT);
    });
  }

  it("does not fall back on other errors", async () => {
    const cf = new FakeCloudflare();
    cf.mintStatus = 500;
    await expect(new CloudflareTurn("kid", "tok", cf.fetch).mint(600, "x")).rejects.toThrow(/HTTP 500/);
    expect(cf.calls).toHaveLength(1);
  });

  it("revokes by username", async () => {
    const cf = new FakeCloudflare();
    await new CloudflareTurn("kid", "tok", cf.fetch).revoke("a/b c");
    expect(cf.calls).toEqual([
      { url: `${TURN_API}/kid/credentials/a%2Fb%20c/revoke`, method: "POST", auth: "Bearer tok", body: undefined },
    ]);
    cf.revokeStatus = 500;
    await expect(new CloudflareTurn("kid", "tok", cf.fetch).revoke("u")).rejects.toThrow(/HTTP 500/);
  });

  it("refuses to call out without secrets", async () => {
    const cf = new FakeCloudflare();
    await expect(new CloudflareTurn(undefined, "tok", cf.fetch).mint(600, "x")).rejects.toThrow(/not configured/);
    await expect(new CloudflareTurn("kid", "", cf.fetch).revoke("u")).rejects.toThrow(/not configured/);
    expect(cf.calls).toHaveLength(0);
  });

  it("parses TURN_TTL_S within Cloudflare's 48 h cap", () => {
    expect(parseTtl("43200")).toBe(43_200);
    expect(parseTtl("14400")).toBe(14_400);
    expect(parseTtl(undefined)).toBe(14_400); // default 4 h
    expect(parseTtl("nope")).toBe(14_400);
    expect(parseTtl("-5")).toBe(14_400);
    expect(parseTtl("10")).toBe(60);
    expect(parseTtl("999999")).toBe(172_800);
  });
});
