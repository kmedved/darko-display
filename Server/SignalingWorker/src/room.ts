// The Durable Object for one room, on the WebSocket Hibernation API: the runtime holds the
// sockets while the object sleeps, answers "ping" with "pong" itself, and wakes the object
// only for real messages. All state is in socket attachments (rebuilt in the constructor)
// plus three storage keys (`allow`, `mint:<fp>`, `detached`). The Host policy comes from
// `ALLOWED_HOST_FPS` / `ALLOW_ANY_HOST` (fleet.ts), fixed for the object's lifetime.

import { DurableObject } from "cloudflare:workers";
import { hex } from "./auth";
import { type Attachment, type Ports, RoomCore } from "./core";
import type { Env } from "./env";
import { hostPolicy } from "./fleet";
import { CloudflareTurn, parseTtl } from "./turn";

const WS_PATH = /^\/v1\/rooms\/([0-9a-f]{64})\/ws$/;

export class Room extends DurableObject<Env> {
  private core: RoomCore | undefined;

  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    ctx.setWebSocketAutoResponse(new WebSocketRequestResponsePair("ping", "pong"));
    const restored: Attachment[] = [];
    for (const ws of ctx.getWebSockets()) {
      const att = ws.deserializeAttachment() as Attachment | null;
      if (att) restored.push(att);
    }
    const first = restored[0];
    if (first) {
      const core = this.coreFor(first.room, restored);
      void ctx.blockConcurrencyWhile(() => core.reconcile());
    }
  }

  override async fetch(request: Request): Promise<Response> {
    const room = WS_PATH.exec(new URL(request.url).pathname)?.[1];
    if (!room || !this.ctx.id.equals(this.env.ROOMS.idFromName(room))) {
      return new Response("bad room id", { status: 400 });
    }
    if (request.headers.get("Upgrade")?.toLowerCase() !== "websocket") {
      return new Response("expected a websocket upgrade", { status: 426 });
    }
    const core = this.coreFor(room);
    if (!core.hasCapacity()) {
      return new Response("too many unauthenticated connections", { status: 429, headers: { "Retry-After": "10" } });
    }
    const id = hex(crypto.getRandomValues(new Uint8Array(16)));
    const { 0: client, 1: server } = new WebSocketPair();
    this.ctx.acceptWebSocket(server, [id]);
    core.accept(id);
    return new Response(null, { status: 101, webSocket: client });
  }

  override async webSocketMessage(ws: WebSocket, message: string | ArrayBuffer): Promise<void> {
    const id = this.idOf(ws);
    if (id !== undefined) await this.core?.onMessage(id, message);
  }

  override async webSocketClose(ws: WebSocket, code: number, reason: string, _wasClean: boolean): Promise<void> {
    await this.closed(ws, code, reason);
  }

  override async webSocketError(ws: WebSocket, _error: unknown): Promise<void> {
    await this.closed(ws, 1011, "error");
  }

  override async alarm(): Promise<void> {
    this.core?.sweepExpired();
  }

  private async closed(ws: WebSocket, code: number, reason: string): Promise<void> {
    // workerd leaves the reply to us: echo the peer's close (RFC 6455 §5.5.1); reserved
    // codes (1005, 1006, 1015) can't be sent, so those get 1000.
    const sendable = (code >= 1000 && code <= 1003) || (code >= 1007 && code <= 1014) || (code >= 3000 && code <= 4999);
    try {
      ws.close(sendable ? code : 1000, sendable ? reason : "");
    } catch {
      // already closed (we closed it first)
    }
    const id = this.idOf(ws);
    if (id !== undefined) await this.core?.onClose(id);
  }

  private idOf(ws: WebSocket): string | undefined {
    try {
      return this.ctx.getTags(ws)[0];
    } catch {
      return undefined;
    }
  }

  private coreFor(room: string, restored: Attachment[] = []): RoomCore {
    if (this.core) {
      if (this.core.room !== room) throw new Error("room mismatch");
      return this.core;
    }
    const ctx = this.ctx;
    const socket = (id: string): WebSocket | undefined => ctx.getWebSockets(id)[0];
    const ports: Ports = {
      storage: {
        get: (key) => ctx.storage.get(key),
        put: (key, value) => ctx.storage.put(key, value),
      },
      turn: new CloudflareTurn(this.env.TURN_KEY_ID, this.env.TURN_KEY_API_TOKEN),
      clock: () => Date.now(),
      random: (n) => crypto.getRandomValues(new Uint8Array(n)),
      send: (id, msg) => {
        try {
          socket(id)?.send(JSON.stringify(msg));
        } catch {
          // closing: its close event cleans up
        }
      },
      close: (id, code, reason) => {
        const ws = socket(id);
        if (!ws) return;
        try {
          ws.serializeAttachment(null); // never rehydrate a socket we closed
          ws.close(code, reason);
        } catch {
          // already closed
        }
      },
      persist: (id, att) => {
        try {
          socket(id)?.serializeAttachment(att);
        } catch {
          // closing
        }
      },
      schedule: (at) => void ctx.storage.setAlarm(at),
      log: (msg) => console.warn(`[room ${room.slice(0, 8)}] ${msg}`),
    };
    const hosts = hostPolicy(this.env, ports.log);
    this.core = new RoomCore(room, ports, parseTtl(this.env.TURN_TTL_S), hosts, restored);
    return this.core;
  }
}
