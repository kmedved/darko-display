// Key handling shared with Packages/DarkoRelay (Swift). Every constant and string
// format here is part of the wire contract: change one side, change both.

/** Domain separator for every relay hash and signature (blueprint §3.3, §3.5). */
export const DOMAIN = "darko-display.relay.v1|";

/**
 * DER SubjectPublicKeyInfo prefix of a P-256 key, up to the 65-byte X9.63 point:
 * SEQUENCE { SEQUENCE { id-ecPublicKey, prime256v1 }, BIT STRING (0 unused bits) }.
 * Byte-for-byte `QUICIdentity.p256SPKIPrefix` (vendor/glassact/Sources/GlassActTransport/Identity.swift:130).
 */
export const SPKI_PREFIX = new Uint8Array([
  0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01,
  0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00,
]);

export const HEX64 = /^[0-9a-f]{64}$/;

export type Role = "host" | "viewer";

const utf8 = new TextEncoder();

export function hex(bytes: Uint8Array): string {
  let s = "";
  for (const b of bytes) s += b.toString(16).padStart(2, "0");
  return s;
}

export async function sha256Hex(data: Uint8Array): Promise<string> {
  return hex(new Uint8Array(await crypto.subtle.digest("SHA-256", data)));
}

/** Room ID of a host: hex(SHA-256(DOMAIN + fingerprint)). */
export function roomFor(fp: string): Promise<string> {
  return sha256Hex(utf8.encode(DOMAIN + fp));
}

/** Glass Act key ID of a P-256 public key: hex(SHA-256(SPKI_PREFIX ‖ X9.63 point)). */
export async function fingerprint(pub65: Uint8Array): Promise<string> {
  if (!isP256Point(pub65)) throw new Error("expected a 65-byte uncompressed P-256 point");
  const spki = new Uint8Array(SPKI_PREFIX.length + pub65.length);
  spki.set(SPKI_PREFIX);
  spki.set(pub65, SPKI_PREFIX.length);
  return sha256Hex(spki);
}

/** The exact string a client signs in `hello` (UTF-8, ECDSA P-256 / SHA-256). */
export function authMessage(role: Role, room: string, nonce: string, ts: number): string {
  return `${DOMAIN}auth|${role}|${room}|${nonce}|${ts}`;
}

export function isP256Point(b: Uint8Array): boolean {
  return b.length === 65 && b[0] === 0x04;
}

/** Strict standard base64 (with padding) → bytes; null on anything malformed. */
export function fromBase64(s: string): Uint8Array | null {
  if (s.length % 4 !== 0 || !/^[A-Za-z0-9+/]*={0,2}$/.test(s)) return null;
  try {
    const bin = atob(s);
    const out = new Uint8Array(bin.length);
    for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
    return out;
  } catch {
    return null;
  }
}

export function toBase64(bytes: Uint8Array): string {
  let bin = "";
  for (const b of bytes) bin += String.fromCharCode(b);
  return btoa(bin);
}

/**
 * X9.62 DER `SEQUENCE { INTEGER r, INTEGER s }` → raw 64-byte `r ‖ s` (what WebCrypto verifies).
 * Strict DER: short-form lengths only, minimal positive integers (a 0x00 sign byte only when
 * the next byte's high bit is set), nonzero values of at most 32 bytes, no trailing bytes.
 * Returns null for anything else.
 */
export function derToRaw(der: Uint8Array): Uint8Array | null {
  // Largest P-256 signature: 30 44 (02 21 00 r32) (02 21 00 s32) = 72 bytes.
  if (der.length < 8 || der.length > 72) return null;
  if (der[0] !== 0x30 || der[1] !== der.length - 2) return null;
  const out = new Uint8Array(64);
  let at = 2;
  for (let half = 0; half < 2; half++) {
    if (at + 2 > der.length || der[at] !== 0x02) return null;
    const len = der[at + 1]!;
    at += 2;
    if (len < 1 || len > 33 || at + len > der.length) return null;
    let v = der.subarray(at, at + len);
    at += len;
    if (v[0]! & 0x80) return null; // negative
    if (v[0] === 0x00) {
      if (v.length === 1) return null; // zero
      if (!(v[1]! & 0x80)) return null; // non-minimal padding
      v = v.subarray(1);
    }
    if (v.length > 32) return null;
    out.set(v, half * 32 + (32 - v.length));
  }
  return at === der.length ? out : null;
}

/** Verifies an X9.62 DER ECDSA-P256-SHA256 signature over `message` by `pub65`. Never throws. */
export async function verifyP256(pub65: Uint8Array, message: Uint8Array, der: Uint8Array): Promise<boolean> {
  const raw = derToRaw(der);
  if (!raw || !isP256Point(pub65)) return false;
  try {
    const key = await crypto.subtle.importKey("raw", pub65, { name: "ECDSA", namedCurve: "P-256" }, false, ["verify"]);
    return await crypto.subtle.verify({ name: "ECDSA", hash: "SHA-256" }, key, raw, message);
  } catch {
    return false; // not a point on the curve
  }
}

export interface HelloInput {
  role: Role;
  room: string;
  nonce: string;
  ts: number;
  pub: Uint8Array;
  sig: Uint8Array;
}

/** Checks the `hello` signature; returns the signer's fingerprint, or null. */
export async function verifyHello(h: HelloInput): Promise<string | null> {
  const ok = await verifyP256(h.pub, utf8.encode(authMessage(h.role, h.room, h.nonce, h.ts)), h.sig);
  return ok ? fingerprint(h.pub) : null;
}
