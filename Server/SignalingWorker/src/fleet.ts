// Fleet enrollment: which Host keys may open a room on this Worker. Room ownership
// (`roomFor(fp) == room`) only proves possession of *some* key, and each Host picks its own
// viewers, so without this anyone who finds the URL could host, allowlist themselves, and
// spend the operator's TURN bandwidth. Fails closed: no valid `ALLOWED_HOST_FPS`, no Hosts.

import { HEX64, roomFor } from "./auth";
import type { Env } from "./env";

export type HostPolicy =
  /** Only these key IDs (lowercase 64-hex `QUICIdentity.fingerprint`) may host. */
  | { readonly kind: "enrolled"; readonly fps: ReadonlySet<string> }
  /** Any key may host: `ALLOW_ANY_HOST=1` with no list. Local development only. */
  | { readonly kind: "any" }
  /** No Host may register: `ALLOWED_HOST_FPS` is missing or has no valid key ID. */
  | { readonly kind: "none" };

/**
 * `ALLOWED_HOST_FPS` → its valid key IDs and the number of entries dropped. Entries are
 * separated by commas and/or whitespace, trimmed and lowercased; anything that isn't then
 * exactly 64 hex digits is dropped; duplicates collapse.
 */
export function parseHostFps(raw: string | undefined): { fps: Set<string>; malformed: number } {
  const fps = new Set<string>();
  let malformed = 0;
  for (const entry of (raw ?? "").split(/[\s,]+/)) {
    if (entry === "") continue;
    const fp = entry.toLowerCase();
    if (HEX64.test(fp)) fps.add(fp);
    else malformed++;
  }
  return { fps, malformed };
}

/**
 * The Worker's Host policy. A non-empty `ALLOWED_HOST_FPS` always wins, so a stray
 * `ALLOW_ANY_HOST` can't open an enrolled deployment; `ALLOW_ANY_HOST` counts only as the
 * exact string "1". Misconfiguration is reported through `log`.
 */
export function hostPolicy(env: Pick<Env, "ALLOWED_HOST_FPS" | "ALLOW_ANY_HOST">, log?: (msg: string) => void): HostPolicy {
  const { fps, malformed } = parseHostFps(env.ALLOWED_HOST_FPS);
  const anyHost = env.ALLOW_ANY_HOST === "1";
  if (malformed > 0) log?.(`ALLOWED_HOST_FPS: ignored ${malformed} malformed entr${malformed === 1 ? "y" : "ies"} (want 64 hex digits each)`);
  if (fps.size > 0) {
    if (anyHost) log?.("ALLOW_ANY_HOST=1 ignored: ALLOWED_HOST_FPS is set");
    return { kind: "enrolled", fps };
  }
  if (anyHost) {
    log?.("ALLOW_ANY_HOST=1: any key may host and mint TURN. Local development only.");
    return { kind: "any" };
  }
  log?.("ALLOWED_HOST_FPS has no valid Host key IDs: every Host is refused (not-allowed). Set it with `npx wrangler secret put ALLOWED_HOST_FPS`.");
  return { kind: "none" };
}

export function hostAllowed(policy: HostPolicy, fp: string): boolean {
  switch (policy.kind) {
    case "enrolled":
      return policy.fps.has(fp);
    case "any":
      return true;
    case "none":
      return false;
  }
}

/**
 * The rooms a policy enrolls: `roomFor(fp)` of each enrolled key, none for `none`, and null for
 * `any` (every room). The edge router refuses every other room before a Durable Object exists.
 */
export async function enrolledRooms(policy: HostPolicy): Promise<ReadonlySet<string> | null> {
  switch (policy.kind) {
    case "enrolled":
      return new Set(await Promise.all([...policy.fps].map(roomFor)));
    case "any":
      return null;
    case "none":
      return new Set();
  }
}
