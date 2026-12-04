import type { Room } from "./room";

export interface Env {
  ROOMS: DurableObjectNamespace<Room>;
  /** Secrets (`wrangler secret put`): the Cloudflare Realtime TURN key. */
  TURN_KEY_ID?: string;
  TURN_KEY_API_TOKEN?: string;
  /** Credential lifetime in seconds (wrangler.toml [vars]); clamped to [60, 172800]. */
  TURN_TTL_S?: string;
}
