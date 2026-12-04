// Edge entry: validates the room and the upgrade, then hands the socket to that room's
// Durable Object. Everything stateful lives in Room (room.ts) / RoomCore (core.ts).

import { HEX64 } from "./auth";
import type { Env } from "./env";

export { Room } from "./room";

const WS_PATH = /^\/v1\/rooms\/([^/]+)\/ws$/;

export default {
  async fetch(request, env): Promise<Response> {
    const { pathname } = new URL(request.url);
    if (pathname === "/health") {
      return request.method === "GET" || request.method === "HEAD"
        ? new Response("ok", { headers: { "content-type": "text/plain" } })
        : new Response("method not allowed", { status: 405, headers: { Allow: "GET, HEAD" } });
    }
    const room = WS_PATH.exec(pathname)?.[1];
    if (room === undefined) return new Response("not found", { status: 404 });
    if (request.method !== "GET") return new Response("method not allowed", { status: 405, headers: { Allow: "GET" } });
    if (!HEX64.test(room)) return new Response("bad room id", { status: 400 });
    if (request.headers.get("Upgrade")?.toLowerCase() !== "websocket") {
      return new Response("expected a websocket upgrade", { status: 426, headers: { Upgrade: "websocket" } });
    }
    return env.ROOMS.get(env.ROOMS.idFromName(room)).fetch(request);
  },
} satisfies ExportedHandler<Env>;
