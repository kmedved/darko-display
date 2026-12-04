// Edge entry: validates the room and the upgrade, checks the room against fleet enrollment,
// then hands the socket to that room's Durable Object. Everything stateful lives in Room
// (room.ts) / RoomCore (core.ts).

import { HEX64 } from "./auth";
import type { Env } from "./env";
import { enrolledRooms, hostPolicy } from "./fleet";

export { Room } from "./room";

const WS_PATH = /^\/v1\/rooms\/([^/]+)\/ws$/;

/** The enrolled rooms, worked out once per isolate for each `ALLOWED_HOST_FPS` / `ALLOW_ANY_HOST`. */
let cachedRooms: { key: string; rooms: Promise<ReadonlySet<string> | null> } | undefined;

function roomsFor(env: Env): Promise<ReadonlySet<string> | null> {
  const key = `${env.ALLOW_ANY_HOST ?? ""}|${env.ALLOWED_HOST_FPS ?? ""}`;
  if (cachedRooms?.key !== key) cachedRooms = { key, rooms: enrolledRooms(hostPolicy(env)) };
  return cachedRooms.rooms;
}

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
    // Only an enrolled Host's room has anyone to meet: every other room is refused here, so no
    // request can create or wake a Durable Object for it (ALLOW_ANY_HOST=1 alone skips this).
    const rooms = await roomsFor(env);
    if (rooms !== null && !rooms.has(room)) return new Response("no such room", { status: 404 });
    return env.ROOMS.get(env.ROOMS.idFromName(room)).fetch(request);
  },
} satisfies ExportedHandler<Env>;
