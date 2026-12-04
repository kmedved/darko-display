# Darko relay signaling (Cloudflare Worker)

The internet rendezvous for darko-display's zero-VPN path (Milestone 2, Option B). It does two
things:

1. **Signaling.** A Host and its approved Viewers swap ICE credentials and candidates over a
   WebSocket.
2. **TURN credentials.** It mints short-lived [Cloudflare Realtime TURN][cf-turn] credentials,
   but only for Viewers the Host has allowlisted, and only while the Host is online.

Screen pixels never pass through the Worker. Both the Worker and TURN are trusted **for
availability only**. QUIC mutual TLS with pinned P-256 keys runs end to end, so a hostile Worker
or relay can drop traffic but cannot read or impersonate it.

Each Host key gets its own room. A room is one SQLite-backed Durable Object using the
[WebSocket Hibernation API][cf-hib]. An idle Host socket costs nothing: the runtime itself
answers `ping` with `pong` and doesn't wake the object.

```
src/index.ts   edge router: GET /health, GET /v1/rooms/:room/ws → the room's Durable Object
src/room.ts    Durable Object glue (hibernation, alarm, attachments) → RoomCore
src/core.ts    RoomCore: the whole protocol as a pure state machine (ports: storage, turn, clock, …)
src/auth.ts    key IDs, room IDs, the signed hello string, strict DER → raw ECDSA, WebCrypto verify
src/turn.ts    Cloudflare Realtime TURN mint / revoke, response normalization, URL filter
test/          Vitest: auth, turn, core (every §3.3 rule), room/index glue
```

## Deploy

You need Node 22.12 or later and a Cloudflare account. The Workers **free plan** is enough,
because SQLite-backed Durable Objects are free-tier.

```sh
cd Server/SignalingWorker
npm install
npx wrangler login
```

**1. Create a TURN key.** In the Cloudflare dashboard, go to **Realtime → TURN Server → Create**.
Copy the **Key ID** and the **API token**; the token is shown only once.

**2. Store them as Worker secrets.** Never put them in `wrangler.toml`.

```sh
npx wrangler secret put TURN_KEY_ID
npx wrangler secret put TURN_KEY_API_TOKEN
```

**3. Deploy.**

```sh
npx wrangler deploy          # or: npm run deploy
```

Wrangler prints the URL, for example `https://darko-signaling.<your-subdomain>.workers.dev`.
The first deploy also applies the `v1` migration, which creates the SQLite-backed `Room` class.

**4. Check that it's up.**

```sh
curl https://darko-signaling.<your-subdomain>.workers.dev/health    # → ok
npx wrangler tail                                                    # live logs (mint/revoke failures show here)
```

`TURN_TTL_S` in `wrangler.toml` sets the credential lifetime. The default is `14400` (4 h).
Values are clamped to 60 s–48 h, and 48 h is Cloudflare's maximum. The TTL does two jobs:

- **It caps a relayed session.** TURN allocations can't be refreshed after their credential
  expires, so a session relayed through TURN ends at the TTL. Raise it if your relayed
  sessions run longer than 4 h.
- **It bounds a detached session.** A dropped WebSocket doesn't revoke TURN (see
  [Session lifetime](#session-lifetime-and-turn-revocation)), so those credentials stay
  usable until the TTL expires, unless the viewer leaves the allowlist first.

### Optional: WAF rate limiting on `/v1/rooms/*`

The Worker already limits unauthenticated sockets: at most 8 pending per room, and each must
authenticate within 10 s. A per-IP edge rule also stops connection floods before they reach a
Durable Object. The free plan includes one rate-limiting rule.

WAF rules apply only to traffic through **your own zone**, not to `*.workers.dev`. So first
serve the Worker from a custom domain:

1. Add the custom domain. Either use the dashboard (**Workers & Pages → darko-signaling →
   Settings → Domains & Routes → Add → Custom domain**, for example `relay.example.com`), or add
   this to `wrangler.toml` and redeploy:
   ```toml
   routes = [{ pattern = "relay.example.com", custom_domain = true }]
   workers_dev = false   # so the rule can't be bypassed through workers.dev
   ```
2. Create the rule. Go to **your zone → Security → WAF → Rate limiting rules → Create rule**:
   - **If incoming requests match:** `starts_with(http.request.uri.path, "/v1/rooms/")`
   - **With the same characteristics:** IP
   - **When rate exceeds:** 20 requests per 10 seconds. A Host reconnecting with backoff and a
     few Viewers stay far below this.
   - **Then:** Block, for 10 seconds.

### Point darko-display at it

Clients connect to:

```
wss://<worker host>/v1/rooms/<room>/ws
room = lowercase hex SHA-256("darko-display.relay.v1|" + <host key ID>)
```

The host key ID is Glass Act's `QUICIdentity.fingerprint` (the SPKI pin).

- **Default for every build:** set `RelayDefaults.signalingURL` in `Packages/DarkoRelay`
  (a Swift constant) to `wss://darko-signaling.<your-subdomain>.workers.dev`, or to your custom
  domain.
- **Per host:** a `HostRecordV1.relay.url` override takes precedence. `nil` means "use the
  default", so an M1 device that drops the field does no harm.

## Protocol (v1)

All frames are JSON text, at most **4096 bytes** (UTF-8). Binary frames are refused. Base64 is
standard base64 with padding.

| # | Direction | Message |
|---|---|---|
| 1 | server → client, on connect | `{"t":"challenge","nonce":"<b64, 32 bytes>","exp":<ms>}` (expires after 30 s) |
| 2 | client → server, first and only unauthenticated message | `{"t":"hello","role":"host"\|"viewer","nonce":"<echo>","pub":"<b64 X9.63, 65 bytes>","ts":<unix ms>,"sig":"<b64 X9.62 DER>","dev":"<≤64 chars, optional>"}` |
| 3a | server → host | `{"t":"ready","v":<stored allowlist version, 0 if none>}` |
| 3a | host → server | `{"t":"allow","v":<int>,"fps":["<64 hex>",…]}`. The reply is `{"t":"allow-ok","v"}`, or `{"t":"error","code":"allow-rollback","v":<stored>}` if `v` ≤ the stored version |
| 3b | server → viewer | `{"t":"welcome","sid":"<24 hex>","ice":[{"urls":[…],"username","credential"}]}` |
| 3b | server → host | `{"t":"incoming","sid","viewerFp":"<64 hex>","dev","ice":[…]}` (the host's own credential) |
| 3b | server → viewer | `{"t":"host-offline"}`, then close 4404. Nothing is minted. |
| 4 | both directions | `{"t":"sig","sid","kind":"cred"\|"cand"\|"eoc"\|"restart","data":<any JSON>}`. Relayed as `{t,sid,kind,data}` to that session's peer only. |
| 5 | either → server | `{"t":"bye","sid"}`. Ends the session and revokes both TURN usernames at once. |
| 5 | server → survivor | `{"t":"peer-gone","sid"}`. Sent after a bye, an allowlist removal, a disconnect, a host takeover, or a protocol close. It means the relay can no longer signal for `sid`. It does **not** mean the media path is dead (see below). |
| – | server → client | `{"t":"error","code":"…"}`. Fatal errors are followed by a close with the matching code (below). |

**Signed string** (UTF-8, ECDSA P-256 with SHA-256, DER signature from
`SecKeyCreateSignature(.ecdsaSignatureMessageX962SHA256)`):

```
darko-display.relay.v1|auth|<role>|<room>|<nonce exactly as sent>|<ts in decimal ms>
```

The role, the room, and the socket's own nonce are all inside the signature. So a captured hello
can't be replayed on another socket, in another room, or under the other role.

**Hello checks, in order:**

1. The nonce echo matches. Each nonce is single-use: the first hello consumes it, even if that
   hello fails.
2. The challenge is under 30 s old.
3. `ts` is within ±30 s of the server clock.
4. The signature verifies.

**Host.** The host must own the room: `roomFor(fingerprint(pub)) == room`. Possessing the key is
the registration. A newer host socket replaces an older one: the old socket gets error
`replaced` and close 4409. Its viewers get `peer-gone`, but their TURN credentials are not
revoked, so media that's still flowing survives the takeover.

**Viewer.** A viewer must pass these checks, in order:

1. The host is online.
2. The viewer's key ID is in the allowlist.
3. The room has fewer than 2 live sessions.
4. The viewer has used fewer than 30 session mints in the last hour. Each session is one pair of
   credentials, one for each side, with `customIdentifier = "<room>:<sid>"`.

**Allowlist.** `v` must strictly increase. Use something monotonic, such as the approvals'
edit time in ms. A viewer removed from the list loses its live session at once, along with
every unexpired TURN credential minted for it. That includes sessions whose socket had
already dropped.

### Session lifetime and TURN revocation

Media runs over ICE/TURN, independently of the signaling WebSocket. That socket drops for
reasons that say nothing about the media: Cloudflare routinely recycles long-lived Worker
sockets (`1001 Going Away`), and NATs drop idle TCP while UDP/QUIC keeps flowing. So TURN
revocation follows intent, not sockets:

| Event | Peer hears | TURN credentials |
|---|---|---|
| `bye` from either side | `peer-gone` | **revoked at once** (both usernames) |
| viewer removed from the allowlist | `peer-gone` (the viewer gets error `not-allowed`, close 4403) | **revoked at once**, including the viewer's detached sessions |
| a socket closes or errors (any code, including 1001/1006) | `peer-gone` | detached: valid until `TURN_TTL_S` expires |
| host socket takeover (4409) | `peer-gone` | detached |
| protocol close (4400, 1009, 4429, a viewer sending `allow`) | `peer-gone` | detached |

A detached session's usernames go into a ledger in Durable Object storage (`detached`). That
way an allowlist removal can still revoke them after the socket is gone. Expired entries are
pruned. Past 64 entries, the oldest are revoked.

For clients, this means:

- **`peer-gone` doesn't end media on its own.** QUIC's own close or idle timeout decides
  that. The session just can't be re-signaled through the relay anymore, so there are no
  relayed ICE restarts for that `sid`.
- **To end a session, send `bye`.** That's the only way a client revokes TURN.
- **After a drop, reconnect the WebSocket with backoff.** A Host reclaims its room with a
  fresh `hello`. A Viewer that needs signaling again joins as a new session, with a new
  `sid` and new credentials. Its old media can keep running on the old credentials until
  they expire.
- **Keep the socket open while you can.** A 25 s `ping` keeps NAT bindings alive and costs
  nothing, because the runtime answers with `pong`.

| Close | Meaning (`error.code`) |
|---|---|
| 1000 | `bye` / `peer-gone`: the session ended normally |
| 1009 | `too-big`: frame over 4096 bytes |
| 1011 | `turn-unavailable`: the TURN mint failed. Any half that was minted is revoked. |
| 1013 | `too-many-pending`: 8 sockets in this room are already unauthenticated. Normally refused before the upgrade, with HTTP 429 and `Retry-After: 10`. |
| 4400 | `bad-request`: malformed JSON or fields, a binary frame, a non-hello first message, or a second hello |
| 4401 | `bad-nonce`, `challenge-expired`, `clock-skew`, `bad-signature` |
| 4403 | `wrong-room` (the host key doesn't own this room), `not-allowed`, `forbidden` (a viewer sent `allow`) |
| 4404 | host offline (message `{"t":"host-offline"}`) |
| 4408 | `auth-timeout`: no valid hello within 10 s (the Durable Object's alarm) |
| 4409 | `replaced`: a newer host socket took over |
| 4429 | `rate-limited`: over 200 messages a minute on this socket, or over 30 mints an hour for this key |
| 4503 | `busy`: the room already has 2 sessions |

`{"t":"error","code":"unknown-session"}` (for `sig` or `bye` with a `sid` that isn't yours)
and `unknown-type` don't close the socket.

ICE URLs are filtered to the five that DarkoICE uses:

- `stun:…:3478`
- `turn:…:3478?transport=udp`
- `turn:…:3478?transport=tcp`
- `turns:…:5349?transport=tcp`
- `turns:…:443?transport=tcp`

A TURN URI that omits `?transport=` takes the RFC 7065 §3.1 default: UDP for `turn:`, TCP
for `turns:`. So `turn:…:3478`, `turns:…:443` and `turns:…:5349` are kept, rewritten to the
explicit form above, and deduplicated against it. Cloudflare's `:53` and `:80` alternates
are dropped, with or without a transport.

The Worker calls `POST /v1/turn/keys/{id}/credentials/generate-ice-servers` and falls back to the
older `…/credentials/generate` on a 404 or 405. Both response shapes are normalized to one
`{urls, username, credential}` entry.

## Develop and test

```sh
npm test               # Vitest (also: just test-worker)
npm run typecheck      # tsc, strict
npm run dev            # wrangler dev: real workerd on http://localhost:8787 (no TURN secrets → turn-unavailable)
npx wrangler deploy --dry-run --outdir dist   # bundle and validate the config without deploying
```

`test/vectors/swift-p256.json` holds Swift-generated golden signatures. When it exists, it's
verified automatically; see `test/vectors/README.md`. `test/auth.test.ts` also checks
`SPKI_PREFIX` byte for byte against `vendor/glassact/Sources/GlassActTransport/Identity.swift`,
when the submodule is present.

npm 11's install-script gate is answered in `package.json` (`allowScripts`): the esbuild and
workerd postinstall checks stay off. Their platform binaries arrive as optional dependencies,
so `wrangler dev` and `wrangler deploy` don't need them.

[cf-turn]: https://developers.cloudflare.com/realtime/turn/
[cf-hib]: https://developers.cloudflare.com/durable-objects/best-practices/websockets/
