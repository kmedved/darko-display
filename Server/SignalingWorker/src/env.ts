import type { Room } from "./room";

export interface Env {
  ROOMS: DurableObjectNamespace<Room>;
  /** Secrets (`wrangler secret put`): the Cloudflare Realtime TURN key. */
  TURN_KEY_ID?: string;
  TURN_KEY_API_TOKEN?: string;
  /** Credential lifetime in seconds (wrangler.toml [vars]); clamped to [60, 172800]. */
  TURN_TTL_S?: string;
  /**
   * Secret: the fleet's Host key IDs (lowercase 64-hex `QUICIdentity.fingerprint`), separated
   * by commas and/or whitespace. Only these keys may host. Unset or empty: no Host may (fleet.ts).
   */
  ALLOWED_HOST_FPS?: string;
  /** "1" lets any key host while ALLOWED_HOST_FPS is empty. `.dev.vars` only, never deployed. */
  ALLOW_ANY_HOST?: string;
}
