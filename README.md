# darko-display

A unified, open-source remote desktop client and Mac host for **Mac → Mac**, **iPhone → Mac**, **iPhone Duo → Mac**, and **iPad → Mac**—combining **true bit-exact lossless static pixels**, **hardware-compressed video motion**, **low-latency Mac audio**, and **LAN / Tailscale / zero-VPN internet connectivity**.

Built by combining the best open-source building blocks rather than reinventing them:

- **Core engine & Mac apps:** [`brianmario/glassact`](https://github.com/brianmario/glassact) (`v26.12+`, MIT) — single-connection QUIC v1 / mTLS 1.3 transport, 64×64 lossless pixel tiles (`RAW`/`LZ4`/`LZBITMAP`/`VP8L`), hardware HEVC / Metal+Rust AV1 motion overlay, virtual displays, single-window & multi-display switching, clipboard sync, Sparkle updates, CLI/MCP.
- **iPhone & iPhone Duo ergonomics:** [`Stratechery/duo-desktop`](https://github.com/Stratechery/duo-desktop) (MIT) — Follow Pointer, off-picture trackpad & modifier key band, folded cover-screen dialog responder, Face ID / Touch ID lock & Keychain Mac auto-unlock, multi-monitor overview & edge-crossing, private iCloud host-list sync.
- **Audio & mobile-native Mac features:** [`Saffsanity/sill`](https://github.com/Saffsanity/sill) (Apache 2.0) — separate `ScreenCaptureKit` → `AudioToolbox` AAC-ELD → `AVAudioEngine` audio pipeline, iOS 27.1 `DuoPostureReader`, per-window `Aa` text scaling, Picture-in-Picture, Mac menu bar forwarding, privacy screen curtain, and USB/Direct Wireless ideas.
- **Internet path:** [`pion/ice`](https://github.com/pion/ice) v4.4.10 (MIT) under Glass Act's QUIC, a small Cloudflare Worker for signaling, and Cloudflare Realtime TURN.

## Status

- **Milestone 1 (daily driver: LAN & Tailscale, 3-mode fidelity, Mac audio)** — done.
- **Milestone 2 (zero-VPN internet access + productivity extras)** — done: everything in [Milestone 2](#milestone-2) below is implemented and covered by the test matrix in [Building and testing](#building-and-testing).
- **Milestone 3 (Picture in Picture, menu bar forwarding, Privacy Curtain, USB / Direct Wireless)** — implemented and hardened: see [Milestone 3](#milestone-3). Picture in Picture (iPhone hardware) and Direct Wireless over AWDL (two physical Macs) are hardware-verified; on-device checks for real-display Privacy Curtain and USB-C cable remain.

See [ARCHITECTURE_PLAN.md](ARCHITECTURE_PLAN.md) §3 for the milestones and the full design.

| App | Platform | Built from |
| --- | --- | --- |
| **Darko Host** | macOS 14.4+ | Glass Act's Host sources (`vendor/glassact/Apps/{Host,Shared}`) + `Apps/MacHost` |
| **Darko Viewer** | macOS 15.5+ | Glass Act's Viewer sources (`vendor/glassact/Apps/{Viewer,Shared}`) + `Apps/MacViewer` |
| **Darko Display** | iOS 27+ (iPhone, iPhone Duo, iPad) | `Apps/iOS` + two leaf files of Glass Act's iPad app |

The Mac apps compile upstream's app sources unchanged and plug in through the fork's two extension points (`HostExtensionPoint`, `ViewerExtensionPoint`; `vendor/glassact/docs/DESIGN.md` §15). Darko apps interoperate with stock Glass Act peers: a stock Viewer or Host simply never sees darko-display's extension, and each session feature below (Auto-Unlock, All Screens, per-window Aa, the input lease, the menu bar, the Privacy Curtain) is negotiated through its own `DarkoFeatures` bit, so a peer without it keeps the older behaviour. Picture in Picture is the device's own and needs no bit.

## Milestone 2

### Zero-VPN internet access (Option B)

A saved Mac is reachable from anywhere with no VPN or Tailscale. When you connect to a saved Mac, every saved address is asked at once, pinned to the Mac's key, while an ICE session pre-warms in parallel. Among the paths that answer, the order is USB → LAN → Direct Wireless → Tailscale / MagicDNS → relay, and a better path that is still pending holds up a ready one only briefly. If a direct path wins, the pre-warmed ICE session sends `bye`. The session shows its path (*Direct · LAN*, *Direct · Tailscale*, *Internet · P2P*, *Internet · Relayed (UDP / TCP / TLS 443)*) and round trip; on iOS, `PathMonitor` triggers path re-selection when the device changes networks (Wi-Fi ↔ cellular).

- **`Go/DarkoICE`** — [Pion ICE](https://github.com/pion/ice) v4.4.10 behind a small C API (`include/darko_ice.h`), built by `scripts/build-ice.sh` as a Go c-archive for macOS arm64, iOS arm64 and the arm64 iOS Simulator and packaged as `Packages/DarkoRelay/Binaries/DarkoICE.xcframework` (git-ignored; `just ice`). `cmd/turnd` is a local pion/turn server for the tests.
- **`Packages/DarkoRelay`** — the Swift side: the signaling client, `ICEPacketTransport` (the ICE path underneath Glass Act's QUIC through the fork's `PacketTransport` seam, 1200-byte datagrams over ICE), `ICESession`, the Host's `RelayHost` and the Viewer's `ConnectionPathSelector` and `PathMonitor`.
- **`Server/SignalingWorker`** — a Cloudflare Worker with one SQLite-backed Durable Object per Host key (WebSocket Hibernation, so an idle Host costs nothing). Host and Viewers authenticate with their pinned P-256 keys; the Worker relays ICE credentials and candidates and mints short-lived [Cloudflare Realtime TURN](https://developers.cloudflare.com/realtime/turn/) credentials (UDP, TCP and TLS on 443), only for Viewers the Host has approved, and only while the Host is online.

The Worker and TURN are trusted **for availability only**: QUIC mutual TLS with pinned keys runs end to end, so neither can read or impersonate a session. Screen pixels never pass through the Worker.

**Deploy your own Worker** (Cloudflare's free plan is enough): follow [Server/SignalingWorker/README.md](Server/SignalingWorker/README.md#deploy). It covers the TURN key, the Worker secrets, `npx wrangler deploy`, and optional WAF rate limiting.

**Point the apps at it.** Each app looks for a signaling URL in this order: a URL set for that one saved Mac, then the device's own URL, then the build's default.

| Where | How |
| --- | --- |
| Every build (default) | Set `RelayDefaults.signalingURL` in `Packages/DarkoRelay/Sources/DarkoRelay/RelayDefaults.swift` to `wss://darko-signaling.<your-subdomain>.workers.dev` (or your custom domain). It is `nil` in this repository, so the relay stays off until one of these three is set. |
| Darko Host | Status menu › **Set Signaling Server URL…**; **Use Zero-VPN Relay** turns it on or off. The Host keeps its room open while it runs and publishes its approved Viewers' keys. |
| Darko Viewer | Settings › Picture › **Enable Zero-VPN Relay** and **Signaling Server URL**. |
| Darko Display (iOS) | Connect screen › Settings › **Zero-VPN Relay**. A saved Mac's own switch and optional server are in its **Settings…** (My Hosts context menu, or the session's connection info). The per-Mac settings sync with the iCloud host list. |

`https://` URLs are accepted and rewritten to `wss://`. Hosts and Viewers must point at the same Worker.

### Mac Auto-Unlock

When the Mac you're connected to is at its lock screen, Darko Display or Darko Viewer types its password for you.

- **Saved on one device only.** The password lives only in that device's Keychain (`MacPasswordVault`: this device only, behind user presence), keyed by the Mac's host key. It is never stored in iCloud, the host list, UserDefaults or a log. On iOS, saving needs the app's Face ID / Touch ID lock to be on, and turning the app lock off deletes every saved password. The Mac Viewer asks for Touch ID each time the Mac locks.
- **Strict sending rules.** The password goes only to the exact key it was saved for, never on a trust-on-first-use dial, and never over a TURN-relayed path (direct LAN, Tailscale, USB, Direct Wireless, and direct ICE P2P are permitted; TURN relay is refused). It travels in a fixed-size `UNLOCK_REQUEST` wire buffer that is zeroed right after encoding (Swift `String` / Keychain memory still follows standard runtime lifetime).
- **Lockout protection, enforced by the Host** (`UnlockRateLimiter`), so a stale saved password can't get the Mac's account locked out. There are three layers:
  1. Per Viewer key: one typed attempt per lock of the screen, and a 15-minute cooldown after a wrong password.
  2. Across all Viewers, persisted: after 2 wrong passwords in a row, every request is refused until the Mac is unlocked some other way.
  3. Across all Viewers: at most 3 typed attempts in any 10 minutes.
- **The Host types only when it is safe** (`UnlockTypingGate`): the lock screen must be on the console and its password field ready. It refuses agents, view-only keys and other users' lock screens. It also needs Accessibility and the Host's own **Allow Darko Devices to Unlock This Mac** setting.

To turn it on, open a saved Mac's **Settings…** (iOS) or **Auto-Unlock…** (Mac Viewer, saved Mac's context menu), then choose **Unlock Automatically**.

### All Screens overview and edge-crossing

- **All Screens** (iOS Source menu, Mac Viewer View menu) maps the Mac's displays as they are arranged, each with a live snapshot. Tap or click one to share it, with the pointer in its middle. The Mac Viewer also has View › **Next Screen** / **Previous Screen**.
- Snapshots are JPEG, 8 KiB chunks paced every 25 ms (about 2.6 Mbit/s at most). They travel on darko-display's own **bulk stream (`0xDB`)** at bulk priority, so they never hold up input, the control stream or the audio stream (`0xDA`). With a stock Glass Act Host, the overview falls back to `DISPLAY_LIST`'s own thumbnails.
- **Pointer edge-crossing:** push the trackpad pointer past the edge of the shown screen and the Mac switches to the screen on that side, with the pointer at the same spot. The rules are Duo Desktop's: sideways first, 1 pt counts as touching, and a gap is a wall.

### Per-window Aa resizing

With Single Window, the **Aa** control resizes the shared Mac window itself so its text reads at the size you pick on the device. This is `SillWindowResize`, derived from Sill (Apache-2.0).

- **In place:** an Accessibility resize of the real window to fit the device's panel at the chosen text scale. This is also the fallback.
- **Stage:** the window moves onto an extended virtual display of its own, sized for the device. The display comes from Glass Act's `VirtualDisplay` and is never mirrored.
- **Restoration:** every window goes back to where it was when it stops being shared, Aa is turned off, the screen locks, the Host quits or a signal lands. If you moved it at the Mac in the meantime, it keeps its new place and gets its own size back; if you resized it, it's left alone. A **crash-safe ledger** (`WindowLedgerStore`) is written before the first move. At the next launch it restores any window a crash or SIGKILL left behind, but only windows that are provably stranded and untouched. Window titles are stored only as hashes.

### Input freshness lease

A tap sent just before the network stalls is already queued on QUIC's reliable stream. Without a guard, it would reach the Mac seconds later, after the link recovers. darko-display's Host-issued input lease (`DARKO_EXT` sub-ops `0x50`–`0x54`) prevents that:

- The Host issues short-lived tokens (`INPUT_LEASE`) every heartbeat. The Viewer stamps every input with its current token when it recognizes the gesture (`INPUT_STAMP`).
- The Host refuses any input whose token is older than the lease's age limit, measured on its own clock, so the two clocks never need to agree.
- A Viewer whose lease ages out shows **Connection paused**. It reopens only after a fresh lease, a new picture, and the Host's acknowledgement of that very resync (`INPUT_RESYNC` / `INPUT_RESYNC_ACK`). Nothing is buffered for later.
- If nothing fresh comes back for the age limit while the Host holds a button or key this session pressed, the Host lets go of it itself (`INPUT_LEASE_ACK`). A drag or a held key can't stay down through a blackout.

## Milestone 3

### Picture in Picture (iPhone and iPad)

The session's picture keeps playing in a Picture in Picture window while you use other apps. It is **off by default** (a setting): while it plays, the network, the Mac's stream and its sound keep running in the background, which App Store Guideline 2.5.4 allows only for the feature actually in use, so PiP is offered only while a picture is showing, and a paused PiP window stops after 10 minutes. The rules are `PiPPolicy` (DarkoCore).

- **App Lock wins.** PiP is never offered when App Lock relocks immediately, and otherwise stops 1 s before App Lock's relock comes due (the lease cutoff). A lock always ends it; the display layer is cleared with `flushAndRemoveImage()` so no frame of the Mac lingers in the PiP window, its restore animation or the app switcher.
- The Mac's sound follows PiP (DarkoAudio's `PictureInPictureAudio`, derived from Sill).

### Mac menu bar forwarding

The menus of the app in front on the Mac, on the device: a **Menus** button (iPhone, iPad) and, on iPadOS 26/27, the system's own menu bar.

- **Lazy, like Sill:** the Host's Accessibility mirror (`SillMenuMirror`) reads the top level (up to 32 menus), then one menu at a time (up to 500 items) when it is opened, never the whole tree. Reading a menu makes its app validate it, so nothing is read without a subscriber.
- **Channel split:** a tree (`MENUBAR_TREE`, `DARKO_EXT 0x61`) of 8 KiB or less rides the control stream; a larger one goes, byte for byte, as TLV `0x20` on darko-display's bulk stream (`0xDB`), so a 500-font menu never delays input.
- **Safe to press:** a menu choice (`MENUBAR_INVOKE`) is stamped with the Input Freshness Lease like any input, re-checked against the menu's version, and refused while the Mac is locked or another user has the screen, without touching the app.

### Privacy Curtain

While you work on the Mac remotely, its own screens can be dark (View › Curtain the Mac's Screen on the Mac Viewer, the session controls on iOS, or a saved Mac's **Curtain Screen While Connected**, synced with the host list). The code is `SillPrivacyCurtain`, derived from Sill; it needs the unsandboxed Darko Host (Developer ID), as shipped.

- **How:** one opaque black window per screen at window level **1501** (above everything but the lock screen), left out of the capture with ScreenCaptureKit's excluded windows, so the Viewer keeps seeing normal pixels. The curtain reports itself up only once that exclusion is confirmed, so the remote picture never goes black. It never touches display gamma.
- **Lock before lift:** when the session ends, the curtain waits 5 s for a reconnect, then locks the Mac and lifts only once the lock screen is confirmed. If the lock can't be confirmed it stays dark and tries again until it is, or until someone at the Mac lifts it locally: the **⌃⌥⌘⎋** hotkey, ⌃⌘Q (which locks), or Esc ×3 when that setting is on. A key or click at the Mac locks it; a local unlock takes the curtain back for the rest of the session, while a remote Auto-Unlock keeps it dark.
- **Caveat:** the curtain is windows owned by the Host process. Quitting the Host, or a signal it handles, lifts it on the way out; but if the Host process dies (a crash, `kill -9`), the window server removes its windows at once and the desktop shows. The in-process watchdog only relaunches a hung Host; it can't keep the desktop concealed after the process is gone. A stopped process (a debugger breakpoint, `SIGSTOP`) keeps it dark, so Debug builds refuse the curtain while being traced.

### USB and Direct Wireless

Two nearby links run Glass Act's QUIC unchanged (`Packages/DarkoDirect`, `NWPacketTransport: PacketTransport`):

- **USB:** a USB-C iPhone or iPad cabled to the Mac is an IP link (CDC NCM, IPv6 link-local); there is no usbmuxd. The app finds the Host's `_glassact._udp` listing on the wired interface and dials it pinned to that interface; the Host's existing UDP listener answers. Plugging in moves a session up to USB once the cable has settled; unplugging falls back to the LAN within seconds. A Mac-to-Mac cable is already a LAN (Thunderbolt Bridge).
- **Direct Wireless** (peer-to-peer Wi-Fi, AWDL) works with no network between the devices. Off by default on the Host (status menu › **Direct Wireless Connection**). AWDL adds jitter on the Wi-Fi radio, so the Host stops advertising `_darko-p2p._udp` during non-AWDL sessions (keeping the listener up while idle or during an AWDL session), and devices browse it only while not connected (Search Nearby, or a Connect to a Mac reached that way before). Outside a pairing window a listing carries no name, only a privacy tag that rotates with every advertisement and every 15 minutes while idle, and that only devices already knowing the Mac's key can match. Only approved devices get in, without a prompt; **Allow New Devices Over Direct Wireless (5 min)** opens a pairing window in which new ones see the Mac's name and get the usual approval prompt.
- **Path priority:** USB → LAN → P2P Wi-Fi → Tailscale / MagicDNS, with the ICE relay pre-warmed in parallel and used only when all of them fail (`ConnectionPathSelector`). A nearby link proves nothing until its pinned QUIC handshake completes, so an already-connected relay stays warm as its standby until then.
- **Same-key takeover:** when a device redials on a new path (a cable pulled, Wi-Fi to cellular), the Host lets its own key replace its established session at once instead of refusing it until the dead path's 30 s idle timeout (a small `vendor/glassact` change, `QUICSessionTakeoverTests`).

### Remote Mac mic

Your iPhone or iPad as the Mac's microphone (`DarkoFeatures.remoteMic`, `DARKO_EXT` `0x90`–`0x94`). Touch and hold the trackpad deck's mic, or choose **Use as Mac Mic** in the session controls or the Connection sheet. While it is on, an orange **Stop Mic** button always shows.

- **How it gets there:** the device encodes its microphone as AAC-ELD (48 kHz mono, 32 kbps, 10 ms packets) and sends it over the session. Darko Host decodes it and hands it to **Darko Microphone**, a virtual input any Mac app can record from.
- **The driver** (`Drivers/DarkoMicrophone`) is a small sandboxed `AudioServerPlugIn` with no networking. Darko Host carries it; nothing is installed until you choose **Remote Mic › Install Darko Microphone Driver…** in the Host's menu, or run `scripts/darko-mic-driver install`. Both need an administrator and restart Core Audio, and say what is using audio first. A signed driver takes sound only from a Darko Host signed by the same team.
- **It ends for good** on a Stop, the app leaving the front, App Lock, the Mac locking or disconnecting, a call or another app taking the microphone, headphones coming or going, or dictation starting on the device. It never starts again by itself.
- **The Mac's default microphone** switches to Darko Microphone for the session, never while another microphone is recording, and goes back after. The previous one is written down first, so a crash gives it back at the next launch. If you pick another microphone meanwhile, your choice stands.
- **"Your Mac is listening"** shows when a Mac app records from Darko Microphone. The Host's **Remote Mic** mode is Off, Ask (the default) or Always. Always starts the mic by itself only if the device's own **Allow Mac to Start iPhone Mic** is on too (off by default), and Darko is open and unlocked.
- **View-only keys and agents** never get it.

**With Afterword** (Mac dictation): turn the mic on, then hold Afterword's own push-to-talk key (Right Option by default) as usual. Afterword uses the Mac's default microphone when no USB one is plugged in (a MacBook, a Mac mini). It prefers a USB microphone over a virtual one, so on a Mac that has one plugged in it keeps using that.

**Whole-Screen Touchpad** (View menu, Connection sheet, Settings; off by default) makes the picture one large trackpad: one finger moves the pointer, two scroll, a tap clicks, a two-finger tap right-clicks, and tap-then-hold drags.

### Signaling Worker hardening

- **Fleet enrollment, fail closed:** only Host keys listed in the Worker's `ALLOWED_HOST_FPS` secret may open a room (and so cause TURN credentials to be minted). With the secret missing, empty or invalid, every Host is refused. See [Server/SignalingWorker/README.md](Server/SignalingWorker/README.md#deploy).
- **`preview_urls = false`** in `wrangler.toml`: no per-version preview URLs that would bypass a custom domain's WAF.

## Repository layout

```
project.yml            XcodeGen spec → DarkoDisplay.xcodeproj (generated, git-ignored)
Justfile               gen, build and test recipes (`just` lists them)
Config/                xcconfigs (project, per app, signing, version, Sparkle), entitlements, the Mac apps' Info.plists
Apps/
  MacHost/             Darko Host's extension: fidelity, audio, relay host, Auto-Unlock service, per-window Aa, menu bar
                       mirror, Privacy Curtain, Direct Wireless, remote mic, status menu
  MacViewer/           Darko Viewer's extension: fidelity, audio, relay settings, Direct Wireless, All Screens,
                       Auto-Unlock, Privacy Curtain, iCloud host list
  iOS/                 Darko Display (SwiftUI): GlassActDerived/, DuoDerived/, Darko/
Packages/
  DarkoKit/            DarkoCore (wire, fidelity, layout, input lease, PiP policy), DuoDerived (incl.       MIT
                       AutoUnlock, MultiScreen), DarkoSync (host directory)
  SillDerived/         SillPosture, SillTextScale, SillTextScaleUI (Aa), SillWindowResize (per-window Aa),  Apache-2.0
                       SillMenuMirror, SillMenuUI (menu bar), SillPrivacyCurtain
  DarkoAudio/          DarkoAudioWire, DarkoAudioCodec (AAC-ELD), DarkoAudioHost, DarkoAudioPlayout          Apache-2.0
  DarkoEngine/         DarkoHostEngine (macOS), DarkoViewerEngine: session glue on Glass Act's engines      MIT
  DarkoRelay/          zero-VPN path: signaling client, ICE packet transport, path selector (+ DarkoICE)    MIT
  DarkoDirect/         nearby links: NWPacketTransport, USB / Direct Wireless discovery, AWDL listener       MIT
Drivers/DarkoMicrophone/  "Darko Microphone", the remote mic's virtual input (AudioServerPlugIn, C)          MIT
Go/DarkoICE/           Pion ICE behind a C API → DarkoICE.xcframework (scripts/build-ice.sh); cmd/turnd     MIT
Server/SignalingWorker/  Cloudflare Worker + Durable Object: signaling and TURN credentials (TypeScript)     MIT
Tests/
  DarkoDisplayTests/   app-hosted unit tests (iOS simulators)
  DarkoDisplayUITests/ launch smoke tests (iPhone Duo simulator)
scripts/
  build-ice.sh         Go/DarkoICE → Packages/DarkoRelay/Binaries/DarkoICE.xcframework (--if-needed skips when current)
  darko-mic-driver     installs, removes or checks the Darko Microphone driver
  test-ios.sh          DarkoDisplayTests on three simulators at once
  xcode/bundle-notices.sh   build phase: licenses, notices and GLASSACT_COMMIT into every app bundle
Licenses/              Duo Desktop's license, DarkoICE's third-party notices, darko-display's acknowledgements
vendor/glassact/       git submodule: kmedved/glassact, branch darko-v26.12.0 (Glass Act v26.12.0 + darko hooks)
```

## Building and testing

Requirements: Xcode 27.2, [XcodeGen](https://github.com/yonaskolb/XcodeGen) 2.49+, [just](https://github.com/casey/just), Rust via [rustup](https://rustup.rs) with the `aarch64-apple-darwin`, `aarch64-apple-ios` and `aarch64-apple-ios-sim` targets (`vendor/glassact/scripts/build-rust` adds a missing one), Go 1.24+ (`brew install go`) for DarkoICE, and Node 22.12+ for the signaling Worker's tests. The iOS tests use the iOS 27.2 simulators *iPhone Duo*, *iPhone 18 Pro* and *iPad Pro 13-inch (M5)*.

```sh
git submodule update --init       # vendor/glassact
just gen                          # DarkoICE.xcframework if stale, then project.yml → DarkoDisplay.xcodeproj
```

| Recipe | What it does |
| --- | --- |
| `just ice` | Builds `DarkoICE.xcframework` (macOS, iOS, iOS Simulator) from `Go/DarkoICE` if its inputs changed. SwiftPM checks binary targets when it resolves packages, so this runs before anything else. |
| `just gen` | `just ice`, then `xcodegen generate`. Rerun after adding a file or bumping `vendor/glassact`. |
| `just test-ice` | `Go/DarkoICE`'s tests (the C API, sessions, a local TURN relay) under `go test -race`. |
| `just test-worker` | `Server/SignalingWorker`: `tsc` type-check, then the Vitest suite (`npm ci` first when `node_modules` is missing). |
| `just test-logic` | The Swift packages' tests on this Mac: DarkoKit, SillDerived, DarkoAudio, DarkoEngine, DarkoDirect (real QUIC over `NWPacketTransport` on loopback). |
| `just test-relay` | DarkoRelay's tests on this Mac: real QUIC over Pion ICE, including relay-only paths through `turnd` over TURN UDP, TCP and TLS. |
| `just test-glassact` | `vendor/glassact`'s fast suite, then the fork's real-QUIC Darko suites in full (`DarkoStreamTests`, `QUICSessionTakeoverTests`). |
| `just build-mac` | Darko Host and Darko Viewer: Debug, arm64, unsigned → `.build/dd/Build/Products/Debug/`. |
| `just test-ios` | DarkoDisplayTests on the three simulators at once (`scripts/test-ios.sh`). |
| `just test-ios-ui` | DarkoDisplayUITests (launch smoke tests) on iPhone Duo. |
| `just test-all` | All of the above, in order. |

Each app target runs `vendor/glassact/scripts/build-rust --xcode` before compiling (Glass Act's Rust library: AV1 and QUIC) and `scripts/xcode/bundle-notices.sh` after, so a plain Xcode build needs nothing else once `just gen` has run. Open `DarkoDisplay.xcodeproj` after `just gen` to work in Xcode; never edit the generated project, edit `project.yml` and `Config/` instead.

`just bump-glassact` moves the submodule to the fork branch's tip, checks that `Config/InfoPlists/DarkoHost-Info.plist` and `DarkoViewer-Info.plist` still match upstream's Host and Viewer plists key for key, and regenerates the project.

## Signing

Everything builds unsigned by default (the recipes pass `CODE_SIGNING_ALLOWED=NO`). To sign with your own Apple developer team, create `Config/Signing.local.xcconfig` (git-ignored):

```
DEVELOPMENT_TEAM = ABCDE12345
DARKO_BUNDLE_PREFIX = com.example.darko-display
```

With a team set, the apps switch from `Config/Entitlements/<App>-NoTeam.entitlements` to their full entitlements (keychain group, iCloud/CloudKit container `iCloud.$(DARKO_BUNDLE_PREFIX)`, push) and Swift sees `DARKO_CLOUDKIT`, which turns on the iCloud host list. Unsigned builds use a local one, and that includes the `just` recipes even with a team set: they pass `CODE_SIGNING_ALLOWED=NO`, so the app gets no iCloud entitlement. Use your own `DARKO_BUNDLE_PREFIX` with your own team: the default is registered to the project owner's. macOS ties Screen Recording, Accessibility, Local Network, and Device Control grants to the bundle ID and signing identity (ad-hoc signatures change CDHash on every rebuild, so persistent Host grants and real iOS device installs require a stable `DEVELOPMENT_TEAM`). See `Config/Signing.xcconfig` and `Config/Project.xcconfig` for the details.

Darko Host and Darko Viewer keep their identities, approvals, pinned keys, and logs in `~/Library/Application Support/Darko Display` and `~/Library/Logs/Darko Display` (the `GlassActAppFolder` Info.plist key), apart from stock Glass Act's.

## License

Original code in darko-display is released under the [MIT License](LICENSE). It builds on:

- **Glass Act** (MIT, Brian Lopez) — `vendor/glassact`, including its bundled codecs (libwebp, libaom, av1gpu-derived AV1 code) and Sparkle; see `vendor/glassact/ThirdParty/THIRD_PARTY.md`.
- **Duo Desktop** (MIT, Ben Thompson) — adapted in `Packages/DarkoKit` (DuoDerived, DarkoSync), `Packages/DarkoEngine` (the Host's Auto-Unlock) and `Apps/iOS`; each adapted file names its source.
- **Sill** (Apache-2.0, Noah Saffer) — derived code is isolated in `Packages/SillDerived` and `Packages/DarkoAudio`, each with its own `LICENSE` and `NOTICE`.
- **Pion** (MIT) and the **Go** runtime and standard library (BSD-3-Clause), statically linked into `DarkoICE.xcframework`; see [Go/DarkoICE/THIRD_PARTY_NOTICES.md](Go/DarkoICE/THIRD_PARTY_NOTICES.md).

Every app bundle carries these notices: `Resources/Acknowledgements.txt` (shown in the About panel), the full license and notice texts in `Resources/Licenses/` (10 files, including `Go-DarkoICE-THIRD_PARTY_NOTICES.txt`), and `Resources/GLASSACT_COMMIT`. See [NOTICE.md](NOTICE.md) for the attribution summary.
