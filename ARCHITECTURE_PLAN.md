# darko-display — Consensus Architecture Plan

*Synthesized from independent source-verified reviews of `brianmario/glassact` (`v26.12.0` / `v26.12.1-rc4`), `Stratechery/duo-desktop` (build 97), `Saffsanity/sill` (`16a7d44`), and `n0-computer/iroh` (`v1.6.0`) by Gemini 4 Neon, GPT-6.2 Astra Max, and Claude Fable 5.2 Max.*

---

## 1. Product Requirements (Locked)
- **Clients → Hosts:** **Mac → Mac**, **regular iPhone → Mac**, and **iPhone Duo → Mac** (plus iPad → Mac almost free). Mac-only hosts for v1; Windows/Linux SSH/RDP/KVM deferred to future releases.
- **Visual fidelity:** True **Strict Lossless**, **Hybrid Auto** (lossless static pixels + hardware video motion), and **Compressed / Low-Bandwidth** video modes.
- **Audio:** Low-latency Mac system/app audio in Milestone 1.
- **Connectivity:** Direct **LAN**, **Tailscale**, **and** **Zero-VPN internet access** (Chrome Remote Desktop–style NAT traversal + blind relay).
- **All 7 optional extras included in roadmap (phased across Milestones 1–3):**
  1. Per-window `Aa` text scaling
  2. Picture-in-Picture (PiP)
  3. Face ID / Touch ID lock + Mac auto-unlock
  4. Privacy screen curtain
  5. Multi-monitor overview & pointer edge-crossing
  6. Mac app menu bar forwarding
  7. USB wired & Direct Wireless (AWDL)
- **Distribution:** Paid Apple Developer Program ($99/yr) → private **TestFlight** (no Developer Mode on iPhone), **Developer ID + notarized** macOS Host & Viewer apps, private **CloudKit** host directory.
- **Reuse mandate:** Maximize battle-tested open-source components (MIT / Apache 2.0 / MPL / BSD); avoid reinventing codecs, QUIC, or relays.

---

## 2. Core Consensus Decisions

### 2.1 Base Repo & Integration Strategy (Unanimous)
- **Superproject (`kmedved/darko-display`) + Git submodule (`vendor/glassact`) pointing to our fork of `brianmario/glassact` (`v26.12.0+`, MIT):**
  - Own public repository containing our apps (`Apps/iOS`, `Apps/MacViewer`, `Apps/MacHost` wrapper/extensions) and `vendor/glassact` checked out on release tags / our fork branch.
  - **Why not a versioned SwiftPM dependency?** `glassact` uses `unsafeFlags` and requires a prebuilt Rust staticlib (`libglassact_rust.a`) inside the package directory; upstream's own apps consume it locally.
  - **Why not `.patch` files (Duo Desktop's approach)?** All 10 Duo Desktop patches against `v26.11.4` already fail to apply to `v26.12` (upstream moved +26.5k lines in 12 days).
  - **Upstream hygiene:** Rebase onto **release tags** (never `main`). Keep changes inside `HostController.swift`, `QUICTransport.swift`, `ViewerSession.swift`, and `Control.swift` hook-sized; put custom features in our own modules.
  - **Wire compatibility:** Reserve **one capability bit** and **one message opcode** (negotiating our extensions inside; note upstream already reserved Duo's `0x60–0x68` and `0x70–0x71`, and already upstreamed `DISPLAY_LIST`/`DISPLAY_SELECT`).

### 2.2 Zero-VPN Remote Access: ICE + Cloudflare TURN *Under* `glassact-quic` (Unanimous Rejection of `iroh` & Embedded `tsnet`)
- **Why NOT `iroh`:**
  - Tunneling `glassact-quic` packets inside `iroh` datagrams causes QUIC-over-QUIC double congestion control **and** hits an MTU dead end (QUIC Initial packets must be ≥1,200 bytes; an outer datagram on a 1,200-byte path cannot carry that).
  - Replacing `glassact-quic` with native `iroh` breaks **Secure Enclave P-256 key pinning** (`iroh` uses software Ed25519 keys), falls back to **TCP WebSocket relays** (which stall lossless tiles), and forfeits Glass Act's custom congestion controller (97–99% delivery vs. ~1% NewReno at 1–3% loss).
- **Why NOT embedded `tsnet`:** Still ties every device to a Tailscale control plane and embeds a Go daemon in both apps; Tailscale users already have direct addresses natively.
- **Consensus Design — Packet-Socket Seam in Swift:**
  - Glass Act's Rust QUIC core (`glassact-quic`) never opens a socket; a ~200-line Swift `UDPSocket` in `Sources/GlassActTransport/RustQUIC.swift` does all I/O.
  - Introduce a clean **`PacketTransport`** protocol in Swift beneath `glassact-quic`, backed by:
    1. **Direct path (LAN / Tailscale):** existing `UDPSocket` (default `max_packet = 1232`).
    2. **Internet Zero-VPN path:** ICE + **Cloudflare Realtime TURN** (1,000 GB/mo free, zero server to operate; interchangeable with self-hosted `coturn`), with `max_packet = 1200` to fit TURN framing cleanly without PMTUD.
    3. **Later (Milestone 3):** `Network.framework` P2P/USB adapter plugs into the exact same seam.
  - **Security hardening required before any internet exposure:**
    - Fix `QUICTransport.swift:1217` (host currently follows a packet's source address before authenticating it).
    - Pair locally once; publish host P-256 key IDs in private CloudKit for explicit pinning; set Host `New Viewers` policy to `Don't Allow` on remote paths (disable remote password auth from unknown keys).
- **Recommended Milestone 2 Zero-VPN Stack (Option B — Astra Max & Neon recommendation; Option A kept as lean fallback):**
  - **Recommended — Option B (`Pion ICE v4.4.10` + tiny free-tier Cloudflare Worker WebSocket signaling + Cloudflare Realtime TURN UDP/TLS-443):**
    - Delivers real Chrome Remote Desktop–class reachability: supports TURN over **UDP, TCP, and TLS on port 443** (crucial on locked-down hotel/airport/corporate Wi-Fi that blocks UDP/VPNs) and deterministic **<1 s** connect signaling (vs. Apple's documented indeterminate CloudKit sync timing).
    - Zero VPS to maintain (tiny ~150-line Cloudflare Worker + Durable Object on the free tier), while **CloudKit** still syncs the host directory + pinned P-256 key IDs across devices.
    - Trade-off: adds a Go XCFramework to the Milestone 2 build (not needed in Milestone 1).
  - **Lean alternative — Option A (Fable 5.2 Max recommendation: `libjuice` C + CloudKit signaling + Cloudflare TURN UDP):**
    - Zero hosted Worker, tiny C library (MPL-2.0, no Go runtime), Apple-ID-only signaling—but **UDP-only** and ~3–8 s connect latency. Worth considering only if an afternoon real-network probe shows UDP is never blocked on your travel networks.

### 2.3 Strict Lossless vs. Hybrid vs. Compressed Modes (Resolved via Source Verification)
Upstream's `video: false` alone is **not** strictly lossless: `HostEngine.swift` still permits a **quality-90 lossy WebP first paint**, and `HostController.swift` can independently **halve capture resolution** under load.

| Mode | Exact Host & Wire Behavior |
| :--- | :--- |
| **Strict Lossless** | Native-resolution 8-bit sRGB capture; lossless tiles + VP8L keyframes only. Explicitly disables video overlays, quality-90 lossy WebP first paint, and automatic capture halving. Slower updates under congestion rather than lossy degradation. Switching into Lossless clears any active video overlay and repaints exact pixels (no full reconnect required). Verified via pixel-exact canvas test. |
| **Hybrid Auto** *(Default)* | Glass Act's native sweet spot: lossless 64×64 tiles at rest, hardware HEVC/AV1 overlay during motion, automatic handoff back to bit-exact pixels. |
| **Compressed / Low-Bandwidth** | Aggressive full-screen video region (hardware HEVC baseline, AV1 where supported), lower bitrate ceiling + optional resolution scaling for cellular/weak Wi-Fi. |

### 2.4 Mac Audio Pipeline (Unanimous Reuse of Sill's Design)
- **Codec:** Port Sill's `ScreenCaptureKit` → Apple **`AudioToolbox` AAC-ELD** (48 kHz stereo, 10 ms packets, 128 kbps — measured 15 ms E2E at half Opus's encode CPU, zero third-party audio deps) → `AVAudioEngine` playout.
- **Capture isolation:** Use a **second, dedicated audio-only `ScreenCaptureKit` capture stream** (do *not* attach `capturesAudio = true` to Glass Act's video stream, which restarts on every geometry/display switch and would drop audio). Note: in Single Window mode, label audio accurately as *application audio* (ScreenCaptureKit filters audio at app scope).
- **Transport (Phased):**
  - **Milestone 1:** Dedicated 3rd host-opened **QUIC stream at control priority** with its own preamble byte (zero Rust QUIC scheduler changes; stock viewers ignore unknown streams; drops straight into Sill's ordered `AudioPlayout`).
  - **Later optimization (only if lossy-WAN testing reveals audible stalls):** Add a prioritized audio QUIC datagram lane (prioritized `input > audio > bulk video/tiles`) with 1-packet redundancy or Opus FEC.

### 2.5 Unified Client UX (Mac + Regular iPhone + iPhone Duo + iPad)
- **Decouple Source from View across every client:**
  - **Source:** Full Display (with multi-monitor picker) or Single Window (both already on Glass Act's wire).
  - **View:** `Fit` (default on Mac, iPad, unfolded Duo) vs. `Follow Pointer` + off-picture trackpad & modifier key band (default on regular iPhone; ported from Duo Desktop's MIT client).
- **iPhone Duo posture handling:** Use **Sill's `DuoPostureReader.swift`** (availability-gated iOS 27.1 hinge/fold APIs) rather than Duo Desktop's hard-coded hardware model list. Support flat inner screen, half-open laptop pose (picture above hinge, trackpad/keys below), and folded cover-screen 1:1 dialog responder; preserve session across folds and release held keys/buttons.
- **Mac Viewer:** Keep upstream `Apps/Viewer` nearly stock, adding our mode toggle, audio playback, and remote/CloudKit host picker.

---

## 3. Phased Delivery Milestones (Covering All 7 Extras)

### Milestone 1 — Daily Driver (LAN & Tailscale + Core Fidelity + Audio)
1. **Superproject (`darko-display`) + `vendor/glassact` fork** (`v26.12+`) with own bundle IDs, signing config, Sparkle feed, and license notices (MIT + Apache 2.0 isolated module for Sill-derived code).
2. **Unified iOS target** (`Apps/iOS` supporting iPhone, iPhone Duo, iPad on iOS 27+) + near-stock **Mac Viewer** + **Mac Host**.
3. **3-mode fidelity control:** Strict Lossless (with lossy first-paint & capture-halving suppressed), Hybrid Auto, Compressed.
4. **Mac Audio:** Sill's separate `ScreenCaptureKit` → `AudioToolbox` AAC-ELD stream over control-priority QUIC stream.
5. **High-ROI v1 extras:**
   - **Face ID / Touch ID App Lock** (client-only)
   - **Multi-monitor picker** (wired to upstream `DISPLAY_LIST`/`DISPLAY_SELECT`)
   - **CloudKit private-DB host list** (carrying pinned P-256 key IDs; never secrets)
   - **Virtual-display `Aa` text-size stepper** (point-size geometry scaling on Glass Act's virtual display)
   - **iPhone Duo cover-screen dialog responder** & laptop/flat poses (`DuoPostureReader`)

### Milestone 2 — Zero-VPN Internet Access + Productivity Extras
1. **Swift `PacketTransport` seam** beneath `glassact-quic` + fix `QUICTransport.swift:1217` pre-auth address update.
2. **Zero-VPN NAT traversal + Cloudflare TURN** (Option B: `Pion ICE` + Cloudflare Worker WebSocket + Cloudflare TURN UDP/TLS-443, or Option A fallback; `max_packet = 1200` on relayed paths; Direct vs. Relayed indicator; clean reconnect on Wi-Fi↔cellular handoff).
3. **Mac Auto-Unlock** (Duo Desktop's local-Keychain lock-screen password autofill, gated strictly behind Face ID/Touch ID lock; rate-limited retries).
4. **Multi-monitor overview thumbnails & pointer edge-crossing** (cleanly ported onto reserved wire range).
5. **Full Per-Window `Aa` resizing** (Sill-style Accessibility window resize onto virtual display with guaranteed frame/display restoration on exit).

### Milestone 3 — Advanced OS & Layer Extras
1. **Picture-in-Picture (PiP):** Composite Glass Act's multi-layer output (tile canvas + video overlay + cursor) into a `CMSampleBuffer` feed for `AVSampleBufferDisplayLayer` + iOS background audio session.
2. **Mac App Menu Bar Forwarding:** Accessibility menu-tree reader from Sill (native iOS `Menus` sheet + iPadOS 26 menu bar).
3. **Privacy Screen Curtain:** Track upstream `glassact` #29 and port Sill's `PrivacyCurtain.swift` with display/cursor watchdog recovery (Developer ID Host only).
4. **USB Wired & Direct Wireless (AWDL):** Implement a `Network.framework` (`includePeerToPeer = true`) adapter behind Milestone 2's `PacketTransport` seam.

---

## 4. Pre-Flight Apple & Operational Checklist
- **Build machine:** `macbookpro14` (`m5ProMax.local`, Apple M5 Max 128 GB, Xcode 27.2 `27B52`, macOS 27.3). Needs `rustup` (with `aarch64-apple-ios`, `aarch64-apple-ios-sim`, `aarch64-apple-darwin`) and `xcodegen` installed for Milestone 1 (+ `go` for Milestone 2 if using Pion ICE).
- **Entitlement (apply early):** Request Apple's `com.apple.developer.persistent-content-capture` entitlement for the Developer ID Mac Host (prevents periodic macOS Screen Recording re-prompts on unattended Macs; upstream #9).
- **Export compliance:** Update `Info.plist` / App Store Connect export compliance before TestFlight upload (`rust/quic` implements symmetric AES/TLS, so upstream's "Apple-only encryption" note is stale; answer as standard encryption).
- **CloudKit environments:** Deploy the CloudKit record schema to **Production** before testing on TestFlight / Developer ID builds (Xcode Debug hits Development, TestFlight hits Production).
- **Unattended Mac caveat:** Host runs in a logged-in user session (upstream #30)—works for awake, logged-in Macs, not FileVault pre-login after a reboot (keep a break-glass path).
- **TestFlight cadence:** Internal TestFlight skips App Review and has no Developer Mode requirement; builds expire every 90 days.
