import { describe, expect, it } from "vitest";
import {
  DOMAIN,
  SPKI_PREFIX,
  authMessage,
  derToRaw,
  fingerprint,
  fromBase64,
  hex,
  roomFor,
  sha256Hex,
  toBase64,
  verifyHello,
  verifyP256,
} from "../src/auth";
import { type Key, newKey, rawToDer, signDer, signRaw } from "./helpers";

const utf8 = new TextEncoder();
const fromHex = (h: string) => new Uint8Array(h.match(/../g)!.map((b) => parseInt(b, 16)));

// P-256 generator G as an X9.63 point; goldens computed with `xxd -r -p | shasum -a 256`.
const G =
  "046b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296" +
  "4fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5";
const G_FP = "5cd252fb0ce8932436faf8ccd1040981b89ee4ad6b9fe9e2a2b7e71aacb27cd3";
const G_ROOM = "e9199dbed96e66a8689adfc8278496fb7245702daa07d0aa9d313c9892fc6c0d";

// The Swift source the constant must match, when the glassact submodule is checked out.
const identitySwift = Object.values(
  import.meta.glob<string>("../../../vendor/glassact/Sources/GlassActTransport/Identity.swift", {
    eager: true,
    query: "?raw",
    import: "default",
  }),
)[0];

describe("constants match Glass Act", () => {
  it("SPKI_PREFIX is the 26 bytes of QUICIdentity.p256SPKIPrefix", () => {
    expect(SPKI_PREFIX.length).toBe(26);
    expect(hex(SPKI_PREFIX)).toBe("3059301306072a8648ce3d020106082a8648ce3d030107034200");
  });

  it.skipIf(identitySwift === undefined)("SPKI_PREFIX is byte-identical to Identity.swift", () => {
    const body = /p256SPKIPrefix\s*=\s*Data\(\[([^\]]*)\]\)/.exec(identitySwift!)?.[1];
    expect(body).toBeDefined();
    const bytes = body!.match(/0x[0-9A-Fa-f]{2}/g)!.map((b) => parseInt(b, 16));
    expect(bytes).toEqual([...SPKI_PREFIX]);
  });

  it("WebCrypto's SPKI export is SPKI_PREFIX ‖ point, so fingerprints agree with Swift", async () => {
    const kp = (await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign"])) as CryptoKeyPair;
    const spki = new Uint8Array((await crypto.subtle.exportKey("spki", kp.publicKey)) as ArrayBuffer);
    const raw = new Uint8Array((await crypto.subtle.exportKey("raw", kp.publicKey)) as ArrayBuffer);
    expect(hex(spki.subarray(0, 26))).toBe(hex(SPKI_PREFIX));
    expect(hex(spki.subarray(26))).toBe(hex(raw));
    expect(await fingerprint(raw)).toBe(await sha256Hex(spki));
  });

  it("fingerprint and roomFor match shell-computed goldens", async () => {
    expect(await fingerprint(fromHex(G))).toBe(G_FP);
    expect(await roomFor(G_FP)).toBe(G_ROOM);
    expect(await roomFor(G_FP)).toBe(await sha256Hex(utf8.encode(`darko-display.relay.v1|${G_FP}`)));
  });

  it("fingerprint refuses anything but an uncompressed P-256 point", async () => {
    await expect(fingerprint(new Uint8Array(64))).rejects.toThrow();
    await expect(fingerprint(new Uint8Array(65))).rejects.toThrow(); // no 0x04
  });

  it("authMessage is the documented string", () => {
    expect(DOMAIN).toBe("darko-display.relay.v1|");
    expect(authMessage("viewer", "ab".repeat(32), "bm9uY2U=", 1764763200000)).toBe(
      `darko-display.relay.v1|auth|viewer|${"ab".repeat(32)}|bm9uY2U=|1764763200000`,
    );
  });

  it("base64 is strict", () => {
    expect(fromBase64("AAEC")).toEqual(new Uint8Array([0, 1, 2]));
    expect(toBase64(new Uint8Array([0, 1, 2, 255]))).toBe("AAEC/w==");
    for (const bad of ["AAE", "AA=C", "AA-_", "AAEC\n", "A==="]) expect(fromBase64(bad)).toBeNull();
  });
});

describe("derToRaw", () => {
  const n32 = (fill: number) => new Array(32).fill(fill) as number[];
  const der = (...ints: number[][]) => {
    const body = ints.flatMap((v) => [0x02, v.length, ...v]);
    return new Uint8Array([0x30, body.length, ...body]);
  };

  it("parses plain 32-byte r and s", () => {
    expect(derToRaw(der(n32(0x11), n32(0x22)))).toEqual(new Uint8Array([...n32(0x11), ...n32(0x22)]));
  });

  it("strips the 0x00 sign byte of a high-bit r and s", () => {
    expect(derToRaw(der([0, ...n32(0x81)], n32(0x22)))).toEqual(new Uint8Array([...n32(0x81), ...n32(0x22)]));
    expect(derToRaw(der(n32(0x11), [0, ...n32(0xff)]))).toEqual(new Uint8Array([...n32(0x11), ...n32(0xff)]));
    expect(derToRaw(der([0, ...n32(0x80)], [0, ...n32(0x80)]))?.length).toBe(64);
  });

  it("left-pads short r and s to 32 bytes", () => {
    const r31 = new Array(31).fill(0x33) as number[];
    const s30 = new Array(30).fill(0x44) as number[];
    expect(derToRaw(der(r31, n32(0x22)))).toEqual(new Uint8Array([0, ...r31, ...n32(0x22)]));
    expect(derToRaw(der(n32(0x11), s30))).toEqual(new Uint8Array([...n32(0x11), 0, 0, ...s30]));
    const one = derToRaw(der([0x01], [0x7f]))!;
    expect(one[31]).toBe(1);
    expect(one[63]).toBe(0x7f);
    expect([...one.subarray(0, 31), ...one.subarray(32, 63)].every((b) => b === 0)).toBe(true);
  });

  it("rejects malformed DER", () => {
    const ok = der(n32(0x11), n32(0x22));
    const cases: Record<string, Uint8Array> = {
      empty: new Uint8Array(),
      truncated: ok.subarray(0, ok.length - 1),
      trailing: new Uint8Array([...ok, 0]),
      "outer tag": new Uint8Array([0x31, ...ok.subarray(1)]),
      "outer length": new Uint8Array([0x30, ok[1]! + 1, ...ok.subarray(2), 0]),
      "long-form length": new Uint8Array([0x30, 0x81, ...ok.subarray(1)]),
      "integer tag": der(n32(0x11), n32(0x22)).map((b, i) => (i === 2 ? 0x04 : b)),
      negative: der(n32(0x81), n32(0x22)),
      "non-minimal padding": der([0, ...n32(0x11)], n32(0x22)),
      "non-minimal short": der([0, 0x7f], n32(0x22)),
      zero: der([0], n32(0x22)),
      "zero length": der([], n32(0x22)),
      "33 bytes without sign byte": der([0x01, ...n32(0x11)], n32(0x22)),
      "34 bytes": der([0, 0, ...n32(0x81)], n32(0x22)),
      "one integer": der(n32(0x11)),
      "three integers": der(n32(0x11), n32(0x22), [1]),
      "inner length overruns": new Uint8Array([0x30, 0x06, 0x02, 0x05, 1, 2, 0x02, 0x01]),
    };
    for (const [name, bytes] of Object.entries(cases)) expect(derToRaw(bytes), name).toBeNull();
  });
});

describe("P-256 verification with real WebCrypto signatures", () => {
  it("round-trips 64 signatures through DER and verifies them", async () => {
    const key = await newKey();
    for (let i = 0; i < 64; i++) {
      const msg = utf8.encode(`message ${i}`);
      const raw = await signRaw(key.priv, msg);
      const der = rawToDer(raw);
      expect(derToRaw(der)).toEqual(raw);
      expect(await verifyP256(key.pub, msg, der)).toBe(true);
    }
  });

  it("verifies signatures needing a 0x00 sign byte and with short r or s", async () => {
    const key = await newKey();
    let signByte: Uint8Array | undefined;
    let short: Uint8Array | undefined;
    let shortMsg = "";
    let signMsg = "";
    for (let i = 0; i < 4000 && !(signByte && short); i++) {
      const msg = `probe ${i}`;
      const raw = await signRaw(key.priv, msg);
      if (!signByte && raw[0]! >= 0x80) [signByte, signMsg] = [rawToDer(raw), msg];
      if (!short && (raw[0] === 0 || raw[32] === 0)) [short, shortMsg] = [rawToDer(raw), msg];
    }
    expect(signByte, "found an r with its high bit set").toBeDefined();
    expect(short, "found an r or s under 32 bytes (p ≈ 1/128 per signature)").toBeDefined();
    expect(signByte![3]).toBe(33); // INTEGER r is 0x00 ‖ 32 bytes
    expect(signByte![4]).toBe(0);
    expect(await verifyP256(key.pub, utf8.encode(signMsg), signByte!)).toBe(true);
    expect(short!.length).toBeLessThan(72);
    expect(await verifyP256(key.pub, utf8.encode(shortMsg), short!)).toBe(true);
  });

  it("rejects a wrong message, a wrong key, an off-curve key and bad DER, without throwing", async () => {
    const [a, b] = [await newKey(), await newKey()];
    const msg = utf8.encode("hello");
    const der = await signDer(a.priv, msg);
    expect(await verifyP256(a.pub, msg, der)).toBe(true);
    expect(await verifyP256(a.pub, utf8.encode("hellO"), der)).toBe(false);
    expect(await verifyP256(b.pub, msg, der)).toBe(false);
    const offCurve = a.pub.slice();
    offCurve[64]! ^= 1;
    expect(await verifyP256(offCurve, msg, der)).toBe(false);
    expect(await verifyP256(a.pub, msg, der.subarray(0, der.length - 1))).toBe(false);
    expect(await verifyP256(a.pub, msg, new Uint8Array(64))).toBe(false); // raw, not DER
  });

  it("verifyHello binds role, room, nonce and ts", async () => {
    const key: Key = await newKey();
    const base = { role: "viewer" as const, room: "ab".repeat(32), nonce: toBase64(new Uint8Array(32).fill(7)), ts: 1764763200000 };
    const sig = await signDer(key.priv, authMessage(base.role, base.room, base.nonce, base.ts));
    expect(await verifyHello({ ...base, pub: key.pub, sig })).toBe(key.fp);
    expect(await verifyHello({ ...base, role: "host", pub: key.pub, sig })).toBeNull();
    expect(await verifyHello({ ...base, room: "cd".repeat(32), pub: key.pub, sig })).toBeNull();
    expect(await verifyHello({ ...base, nonce: toBase64(new Uint8Array(32)), pub: key.pub, sig })).toBeNull();
    expect(await verifyHello({ ...base, ts: base.ts + 1, pub: key.pub, sig })).toBeNull();
  });
});

// ---- Swift golden vectors (test/vectors/swift-p256.json, written by DarkoRelayTests) ----------

interface SwiftVector {
  name: string;
  pub: string;
  message: string;
  der: string;
  fingerprint?: string;
  room?: string;
}

const swiftFile = Object.values(
  import.meta.glob<{ vectors: SwiftVector[] }>("./vectors/swift-p256.json", { eager: true, import: "default" }),
)[0];

describe("Swift golden vectors", () => {
  it.skipIf(swiftFile === undefined)("every Swift signature verifies, and tampering breaks it", async () => {
    const vectors = swiftFile!.vectors;
    expect(vectors.length).toBeGreaterThan(0);
    for (const v of vectors) {
      const pub = fromBase64(v.pub)!;
      const der = fromBase64(v.der)!;
      expect(derToRaw(der), v.name).not.toBeNull();
      expect(await verifyP256(pub, utf8.encode(v.message), der), v.name).toBe(true);
      expect(await verifyP256(pub, utf8.encode(`${v.message}!`), der), v.name).toBe(false);
      if (v.fingerprint) expect(await fingerprint(pub), v.name).toBe(v.fingerprint);
      if (v.fingerprint && v.room) expect(await roomFor(v.fingerprint), v.name).toBe(v.room);
    }
  });
});
