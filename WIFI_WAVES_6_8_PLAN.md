# Darko Display — Home Wi-Fi Optimization Plan (Waves 6–8)

**Status:** **v4 — Final Consensus** (Diag 1–6 empirical results + full post-diagnostic review across Neon, Sol, Astra, Opus, and Carbon)  
**Baseline:** `darko-display` `ca16b11` / `vendor/glassact` `c2ffa24` (Test Build 6 code `2e1def2`, local `wave1-cellular`, unpushed)  
**Test Rig:** Mac Studio M5 Max (`en1` 6 GHz Wi-Fi, `192.168.50.89`) ↔ MacBook Air M4 (`en0` 6 GHz Wi-Fi, `192.168.50.139`, 60 Hz panel)  
**Raw Diagnostic Evidence:** `/tmp/darko-diag/` (preserved alongside `/tmp/darko-live/R1`..`R7` and `/tmp/darko-wave1/linktest/`)

---

## 0. Hard Constraints, Guardrails & Eliminated Dead Ends

- **Code-only on this exact Wi-Fi as-is:** No Ethernet on Studio, no `awdl0 down`, no router/placement changes. Treat Studio's wireless hop and home Wi-Fi jitter as a given.
- **Guardrails & sign-off gates:** Hold `3840×2160`, `qloss ≈ 0`, `0` input pauses on Wi-Fi stalls, byte-exact lossless settle, INV-7 zero-alloc hot path (`just test-alloc`), plus **`300k`/`2M`/`3M`/`15M` thin-link replays**, **`hotspot-quic`**, and a **3-second blackout test** (prevents premature cellular downscaling and stale clicks executing after recovery).
- **Discipline:** Runtime toggles on every Wave 6 switch so one deploy gives clean isolated paired A/Bs; one variable per claim before promoting to default. Preserve Apple Development signing identity (`F42504B5F8F741890DF5DD54036CBF13E5024806`, `TeamIdentifier=KBUDR4AV98`, hardened runtime, `NoTeam` entitlements). No pushing/merging or deploying without sign-off.
- **Empirically eliminated dead ends (dropped):**
  - `PrioritizeEncodingSpeedOverQuality = true` (`ave.hevc` M5 Max): `-0.12 ms` at **`+13%` bytes**.
  - `MaximizePowerEfficiency = false` (`ave.hevc` M5 Max): `-0.07 ms`.
  - `lowLatency` (`hevc.rtvc`): **`16.28 ms`** p50 (**slower** than `ave.hevc` `14.35 ms`).
  - `EnableLTR` / `ReferenceBufferCount`: unsupported on `ave.hevc` (use bounded generation restart instead).
  - Full Metal GPU Viewer rewrite: Viewer `blit_p95` is `0.2–6.6 ms`, `blit_to_flip` `0.1–0.4 ms` — defer until the 100–400 ms wins land.
  - Adding `streamUnacked` to `videoBacklogBytes`: double-counts unsent bytes, breaks app-limited `VideoRateController.observe`, and fights Wave 3's 50 ms `extra_acked`.
  - Auto-switching to AWDL (`NearbyPolicy.swift:3`): keep AWDL opt-in.
  - 120 Hz acceptance targets on this rig (MacBook Air panel is 60 Hz).

---

## 1. Pre-Wave-6 Diagnostic Results (Zero App Code Changes, `/tmp/darko-diag/`)

1. **Diag 1 — Keep-Awake Cadence Sweep (`/tmp/darko-diag/diag1/`, 24 randomized trials, 8 Hz bidir probe, zero background `ping`):**
   - `off`: S→A `7.6 / 314.3 / 390.6 / 392.2 ms`, A→S `4.8 / 308.3 / 377.8 / 404.7 ms` (Studio PSM dozes at ~40–50 ms; `peer-60ms` failed at `257.8 / 368.4 / 406.1 ms`).
   - **`gw-10ms` (`192.168.50.1:9`, 28 B):** S→A **`3.4 / 71.5 / 81.5 / 90.0 ms`**, A→S **`2.2 / 54.1 / 74.4 / 94.7 ms`** (max ≤ 95 ms across 3/3 repeats; zero QUIC/WAN/peer wakes).
   - **Key insight from v3 team review (Opus):** The remaining `71.5 ms` p95 and Diag 3's `100/200 ms` beacon-aligned spikes match **receiver-side (MacBook Air) power-save buffering at the AP** during sparse 8 Hz traffic (`bi=100`). Adding an independent, battery-gated **Viewer-side** gateway keep-awake toggle lets us test Host-only vs Host+Viewer directly.
2. **Diag 2 — Rate & Burst Knee + Studio `en1` `FQ_CODEL` (`/tmp/darko-diag/diag2/`, `/tmp/darko-diag/probe_b/`):**
   - Initial single-run sweep showed smooth UDP up to `120M` (`11.2 ms` p95) vs 16.7 ms line-rate bursts (`343 ms` at `60M`, `194 ms` at `120M`).
   - **Follow-up Probe B (3× randomized burst-size sweep, `8/16/32/48 KB` vs 1-pkt `smooth` at `60M` & `100M`):**
     - At `100M`: `smooth` (1-pkt spacing) broke A-MPDU aggregation (`93.2M`, `2.5%L`, `477.5 ms` p95); `8 KB` (`98.5M`, `1.7%L`, `248.5 ms`); **`16 KB` WON CLEANLY (`100.0 Mbit/s`, `0.0%L`, `35.9 ms` p50, `147.5 ms` p95, `215.3 ms` max)**; `32 KB` (`99.6M`, `0.5%L`, `172.1 ms`); **`48 KB` COLLAPSED (`73.9M`, `18.7%L`, `882.1 ms` p95)** — directly explaining why Darko's current `38–45 KB` pacer bursts stall on Wi-Fi!
     - **Goldilocks Wi-Fi burst size = `16 KB` (one clean A-MPDU); never `< 16 KB` and never `45–256 KB`.**
3. **Diag 3 — PMTU, `NET_SERVICE_TYPE_VI`, & `airportd` (`/tmp/darko-diag/diag3/`, `/tmp/darko-diag/probe_b/`):**
   - `1472`-byte `IP_DONTFRAG` passed **100/100 both ways** on this IPv4 LAN path (`1452` QUIC payload).
   - `NET_SERVICE_TYPE_VI` (`AC_VI`) helped at `40M` (`38.7 → 21.1 ms` under competing TCP), **but Probe B proved `AC_VI` HURT at high video rates** (`80M_VI`: `74.3M`, `7.2%L`, `482 ms` p95 vs `80M_BE`: `80.0M`, `0.0%L`, `98 ms` p95; `120M_VI`: `483 ms` vs `380 ms`) due to VI's ~3 ms TXOP limiting aggregation! **Keep `AC_VI` OFF by default.**
   - **Probe B Part 1 (`both_gw10` vs `host_gw10` vs `off`):** Firing `gw-10ms` simultaneously from BOTH Studio and Air caused `2.1%` loss and `318–336 ms` p99 contention (worse than `host_gw10` and `off`). Test Host-only and Viewer-only toggles independently on Build 7; do not enable both unconditionally.
4. **Diag 4 — 10 s `sample "Darko Host" 10` on Real-Desktop Idle (`/tmp/darko-diag/host_idle_sample.txt`):**
   - **`HostEngine.maybeEmitScroll` burned `65%` of `encodeTick`** (`1,757` samples: `1,032` in `probe2DShift`→`memmem` + `~725` in `XXH64` signatures), vs `589` (`22%`) in `VP8LEncodeImage` and `349` (`13%`) in `serviceRegion`/`videoPhase`. Cause: `HostEngine+Scroll.swift:138-146` checks `ledger.qualifies`, which stays true for deferred `pendingRepaint`/`carry` cold tiles at 60 fps, AND `HostEngine.swift:1986` feeds `demandCount = qualCount + governorDeferred` into `formRegion` (causing a dissolve→re-form thrash loop on static idle!).
   - **Cold-connect radio doze (`11:38:11.505`):** With `srtt 167–176 ms` and `inflight 0–5 KB`, `LinkEstimate` capped at `1.56 Mbps` (`SendGovernor` `0.1 MB/s`), tripping `HostController.swift:3601` to auto-scale a 120M LAN session down to `1920×1080`.
5. **Diag 5 + Probe A — M5 Max Encode & M4 Air Decode Sweep (`/tmp/darko-diag/vt_bench.swift`, `/tmp/darko-diag/vt_444/`):**
   - M5 Max encode: 33.2 MB BGRA copy `0.55 ms` p50; `ave.hevc` 4:2:0 `14.35 ms` p50 (`23.7M`); zero-copy BGRA/`420v` `13.73 / 12.33 ms`.
   - **Probe A (`HEVC_Main444` SPS + M4 MacBook Air HW decode):** Confirmed genuine 4:4:4 (`profile_idc=4, chroma_format_idc=3`, vs `profile_idc=1, chroma_format_idc=1`) and **M4 Air decodes 4K 4:4:4 in hardware (`HW=YES`)**: `Air_M4_444_native` (`444v`) `5.26 / 9.13 ms`, `Air_M4_444_BGRA` `8.74 / 12.64 ms` vs `Air_M4_420_native` (`420v`) `1.81 / 4.66 ms`, `Air_M4_420_BGRA` `6.81 / 9.49 ms` (`+42%` bitrate on worst-case dense colored syntax text). Bonus catch: `VTVideo.swift:590` currently requests `32BGRA` from VT, costing `+5.0 ms` on M4 Air vs native `420v` (`+3.5 ms` on `444v`). Keep 4:4:4 opt-in / gated on `≥ 60–80 Mbit/s` proven headroom.
6. **Diag 6 — Zero-Code Build 6 Live 4K Benchmarks (`/tmp/darko-diag/D6_{ts_hevc,lan_hevc,lan_av1}/`):**
   - **Direct LAN HEVC vs same-day Tailscale HEVC:** P2 scroll `28.8` vs `18.3 Mbit/s` (`+58%`), P2 `g2g p50` `34–39` vs `50–65 ms`, P4 typing-over-video `11.0 Mbit/s` / `57 fps` / `97–125 ms` p95 / `0 vskip` (vs TS stall `5.9M` / `17 fps` / `734 ms` p95 / `305 vskip`), P6 drag `124–150 ms` p95.
   - **Post-motion PSM doze proven live:** P3/P5 ping p95 leaped from `72 ms` → **`250–336 ms` (max `440 ms`)** the moment video stopped.
   - **Direct LAN Metal AV1 vs HEVC:** Halved 4K bitrate (`13.4M` P2, `5.6M` P4 at `57 fps`, identical Air CPU `34–35%`), at `+10–15 ms` `venc`/`g2g` and `5–7×` Host CPU (`279–282%` vs `38–54%`). Verdict: **HEVC stays Wi-Fi default; Metal AV1 shines on cellular / constrained (< 15 Mbit/s) links.**
   - **P3 Dissolve (`2.24–2.33 s` on all runs):** `2.15 s` is stillness-hold + pacing; final dissolve took `122 ms`.

---

## 2. Final Waves 6–8 Execution Roadmap (Post-v3 Team Review)

### Wave 6A-0 — Clean Baseline: Kill Idle CPU Contamination & Fix Measurement First
*Land and verify first so `186%` encode CPU and timestamp skew never contaminate later A/Bs.*

1. **Fix `maybeEmitScroll` + `demandCount` thrash bug ([HostEngine+Scroll.swift](vendor/glassact/Sources/GlassActCore/HostEngine+Scroll.swift#L133-L146), [HostEngine.swift](vendor/glassact/Sources/GlassActCore/HostEngine.swift#L1986)):**
   - Gate `maybeEmitScroll`'s tile scan strictly to `0..<worklistFresh` (excluding Pass-1 `pendingRepaint`/`carry` volunteers) **and** fresh damage (`h != lastObservedHash[idx]`), maintaining `lastObservedHash` for lossless-only peers too (not only inside `HostEngine+Video.swift:403`).
   - Require `≥ scrollMinSatisfied` **settled (`ledger.isSettled(idx)`)** shadow tiles inside the bbox before searching; skip `probe2DShift` during active video or after consecutive miss backoff.
   - Stop feeding `governorDeferred` cold tiles into `demandCount` for `formRegion` (kills the dissolve→re-form thrash loop); pin skipped-frame fallback with an explicit-dirty-rect `StrandedTileTest`.
2. **Fix measurement & stack accounting:**
   - **Per-frame `captureUS`:** Carry each submitted frame's own `captureUS` (plus encode-return and wire-send stamps) into async `VIDEO_FRAME` sends (`HostEngine+Video.swift:1318`).
   - **Fix `lost_packets` zero-size bug (isolated commit/toggle):** Only increment `lost_packets` when `size > 0` (`rust/quic/src/recovery.rs:1012`) so lost ACK-only packets never trigger Wave 3 pace/governor cuts; verify effect on Wave 3 stall classification.
   - **Count POSIX UDP send errors:** Track `send`/`sendto` return values in `RustQUIC.swift:470`.
   - **Viewer-originated single-clock `input → changed pixel` probe + present-interval jitter stat:** Inject randomized unique clicks/keys/scrolls (including first click after 0.5 / 2 / 10 s genuinely idle screen) → Studio pixel change → Viewer present timestamp on one clock, reporting **p50, p95, and `> 250 ms` stalls / 1,000 interactions**.

### Wave 6A-1 — Gateway Keep-Awake (Host & Viewer Toggles), Verified LAN-First & Cold-Start Auto-Scale Fix
*Run as a clean 2×2 A/B with the Wave 6A-0 click→pixel probe.*

1. **Out-of-stack gateway keep-awake — separate runtime toggles for Host and Viewer:**
   - Unicast 28 B UDP to the default gateway (`port 9`; IPv6 link-local router fallback on IPv6-only networks), bound via `IP_BOUND_IF` to a **verified, unmetered infrastructure Wi-Fi interface only** (explicitly **disabled on Personal Hotspot** where the gateway is the iPhone itself, on cellular, on non-Wi-Fi, and on route changes; monitor ICMP errors/replies).
   - **Host toggle (`gw-10ms`):** Starts at session accept (before handshake, fixing cold-connect wake!), arms whenever Wi-Fi has been quiet ≥ 10 ms (above 60 fps cadence), gated on `!contentPaused` and active session, sleeping after ~10 s of zero damage + zero input (waking immediately on first input or dirty rect); gate laptop Hosts on battery.
   - **Viewer toggle (`gw-10ms`, separate A/B to test Opus's Air-doze hypothesis):** Gated strictly on Viewer window key/foreground + input or active traffic within the last ~30 s (protects laptop battery).
   - Leave `SendGovernor` capacity logic untouched in the first A/B so pulse effect is isolated cleanly.
2. **Verified LAN-first dial order (`Apps/MacViewer/CloudHostsSection.swift:193-199`):**
   - Verified on-link / fresh Bonjour LAN beats sticky `lastWorking = tailscale` (`lastWorking` tie-breaks within locality; merge Bonjour LAN addresses; preserve explicit addresses, 200 ms race lead, pinned identity, and Tailscale fallback). Log route/interface and click-to-winner.
3. **Fix cold-connect false 1080p downscale WITHOUT breaking `300k–2M` thin cellular (`LinkEstimate.swift:61`, `HostController.swift:3601`):**
   - **Do NOT use a blanket `inflight < 16 KB` byte guard** (saturated `300k–2M` cellular has `cwnd = 4.9–10 KB`).
   - Instead: (a) start Host keep-awake at accept and extend `noteStretch`/`wakeBoundUS` filtering to cold connect; (b) treat sparse startup/under-utilized readings as unknown in `LinkEstimate` only when **`2 * inflight < cwnd` AND `streamUnsent == 0` AND `queuedDatagramBytes == 0` AND `openBatchCount < 2`**; (c) require sustained demand + fresh delivery evidence before halving resolution, logging the exact rule fired. Verify against both the cold-LAN false positive and `300k`/`2M`/`3M`/`15M` replays.

### Wave 6A-2 — Independent Socket & Input Tuning A/Bs
*Each feature behind its own runtime toggle; test independently.*

1. **Coalesced `INPUT`:** Combine prefix + `INPUT` into one ordered control write/flush (`ViewerController.swift:299-304`, `QUICTransport.swift:495-501`).
2. **Path-probed `1452` PMTU (NEVER gated solely on `HostAddress.Kind.lan`, which returns `.lan` for public WAN & VPNs!):**
   - Bump `QUICTransport.requestedDatagramFrameSize` (`1400 → 1452`), honor peer's `max_udp_payload_size`, **validate each path with one padded `1452`-byte QUIC `PING` that gets ACKed** before raising `datagramBudget` (retain `1200` tile budget in the first packet-size A/B, then align `HostEngine.swift:1518`), and immediately clamp back to `1232` on probe failure, path migration, or Tailscale fallback.
3. **`SO_NET_SERVICE_TYPE = NET_SERVICE_TYPE_VI` (separate toggle):**
   - Measure `AC_VI` throughput at `80–120 Mbit/s` first (VI's ~3 ms TXOP can limit aggregation) and verify impact on the shared Host listener socket (`QUICTransport.swift:1917`).

### Wave 6B — Idle-Animation CPU Reduction, Selective Video Claims & Lossless 4K Scroll Lease
*Ship each step cleanly after Wave 6A-0's `maybeEmitScroll` win is measured.*

1. **Move verified `cache.lookup` *before* `PayloadEncodeJob` (`HostEngine.swift:1901`):** Removes `VP8L` encode CPU on exact repeating animation frames (~25–30% of hits), keeping `CACHE_REF` strictly gated on entries the Viewer has ACKed.
2. **Eliminate repeated multi-trial `VP8L` on hot churning tiles (`HostEngine.swift:1843-1856`):** Track per-tile churn (`≥ 4×` in 500 ms) — bypass full-tile + 2-mode `DELTA-VP8L` trials with fast `DELTA-LZ4`/`LZ4` + `CACHE_REF` (no redundant timed `VP8L` re-send for tiles already delivered byte-exactly by `LZ4`!), and scale `VP8L` effort by sustained tile rate.
3. **Selective initial video claims:** On mid-session `formRegion` (`firstBatchSent == true`), claim tiles where **`ackedHash == 0 || currentHash != ackedHash || inflightSeq != 0`** (including in-flight overwrites closes the A→B→A LWW race!) plus `claimPendingTiles`, so untouched exact static text/code never softens for even a single frame.
4. **Byte-and-time-budgeted lossless 4K `SCROLL` lease (promoted from Wave 7 into 6B behind a runtime toggle):** Since we are already editing `HostEngine+Scroll.swift` + `encodeTick`, when `maybeEmitScroll` emits a verified scroll explaining ≥ ~70% of the bbox **and** the uncovered strip's estimated encoded bytes & age fit one refresh's spare tile budget, suppress `formRegion` (preserving Wave 5b's first-frame flood guard; release immediately to video on residual accumulation, verification miss, or scroll-ACK repair).

### Wave 7 — Wi-Fi Pacer Burst Control, Forward OWD Queue Control, Focus-Area Sharpness & Headroom
*All `rust/quic` pacing work preserves `PACE_BURST_US = 4_000`, `PACE_MIN_BURST = 16 KB`, Wave 4 `SUSTAINED_PACE_US`, and Wave 1 cellular replays!*

1. **Wi-Fi pacer burst control (dedicated knob — do NOT modify global `PACE_BURST_US`, `PACE_MIN_BURST`, or `Pacer.set_max_rate`):**
   - First run a quick 3× randomized burst-size sweep (`8/16/32/48 KB` at `60M` and `100M`) + measure Darko's actual live packet departure spacing and timer lateness.
   - Add a **separate post-startup (`self.filled`) Wi-Fi burst cap** (~`16 KB` per release, decoupled from `conn.rs:2440` app-limited idle gap and `conn.rs:2580-2585` `SUSTAINED_PACE_US`), preserve control/input/audio/recovery borrowing, and tighten [RustQUIC.swift:1166-1185](vendor/glassact/Sources/GlassActTransport/RustQUIC.swift#L1166-L1185)'s 2 ms timer slide coalescing + 1 ms leeway (`~100–250 µs` when `deltaUS < 4_000`).
   - Test at current HEVC bitrate first against `hotspot-quic` and `2M/3M` replays. Only add a separate video-stream spread (marking spread-held packets app-limited, never via `set_max_rate`) if live departure-spacing traces still show AP-queue bursts.
2. **Forward one-way delay queue control (shadow-mode first):**
   - Keep `videoBacklogBytes = pending + streamUnsent` untouched. Add Viewer per-frame arrival timestamps behind a caps bit; separate Host pacer delay from wire delay; compute forward OWD above a sliding 10–60 s monotonic baseline with short-window min (100–200 ms) + trend term.
   - Validate in shadow mode against Wave 6's single-clock click probe, then replace `videoNetworkQueueUS` targeting **≤ 10–15 ms standing queue**.
3. **Focus-area fast lossless sharpness (promoted ahead of 4:4:4 — targets proven `2.15 s` measured wait!):**
   - Start paced lossless tile handoff ~250–300 ms after motion stops on proven headroom, **nearest the pointer / focused window first**, keeping video up until exact tiles land, then filling background tiles (pacing static dissolve repaints so `path`/`ping` stay flat).
4. **Unlock smooth LAN headroom + skip-to-now generation restart:**
   - *After #1–#2 hold P2 standing queue ≤ 15 ms:* raise `VideoRateController.maxRate` (`34 Mbit/s`) and `VTHEVCRegionEncoder.baseBitrate` (`36 Mbit/s`), relax the QP-34 ceiling when headroom remains.
   - If post-pacing traces still show stale reliable video head-of-line blocking the first fresh post-stall picture, add bounded video generation restart on a new stream with a fresh IDR (holding last good picture on Viewer until sync presents).
5. **`HEVC_Main444` (experimental, gated on M4 Air decode benchmark first):**
   - Before writing encoder wiring: verify M4 Air 4K 4:4:4 decode latency (ensure it doesn't take 15–20 ms and hurt 60 fps/`g2g`), confirm actual 4:4:4 bitstream chroma, and compare SSIMULACRA2 against 4:2:0 at **equal bitrate** (lower QP cap). If it wins, ship behind a wire caps bit + `canDecodeHEVC444` launch probe + 4:2:0 fallback + `≥ 50 Mbit/s` headroom gate. Keep Metal AV1 prioritized for cellular/constrained (< 15 Mbit/s) links.

### Wave 8 — Native Input Feel, Pre-Tick Viewer Prep & Fast Connect
1. **Native trackpad scroll physics:** Forward `NSEvent.phase` / `momentumPhase` (`CanvasView.swift:523-534`).
2. **Pre-tick Viewer prep & sustained-motion playout pacing:** Test preparing Viewer back surface on frame arrival (`CanvasView.swift:347-375`) and A/B adaptive 0–1 frame playout delay **during sustained motion only** (strictly off during typing/sparse interaction).
3. **Sub-350–500 ms cold connect (currently `1,029–1,094 ms`):** Skip redundant `WindowServer` mode switch when Host already matches `3840×2160` (`HostController.swift`, saves ~343 ms), carry requested geometry in initial greeting (eliminates `hellos=2` `6016×3384`→`3840×2160` rebuild), and overlap Viewer window/surface setup with handshake negotiation.

---

## 3. Wi-Fi Acceptance Targets (Measured vs Targets)

| Metric | R7 Baseline (TS) | Diag 6 Build 6 (Direct LAN, 0 code) | Target (Waves 6–8, clean LAN) |
|---|---|---|---|
| Viewer `input → changed pixel` (4K60, incl. click after idle) | Unmeasured (`314 ms` sparse wake) | Unmeasured (`250–332 ms` post-motion doze) | **p50 ≤ 40–50 ms · p95 ≤ 60–90 ms** (`> 250 ms` stalls / 1k) |
| Mid-scroll / drag Viewer `g2g` p95 | `409–484 ms` | `111–150 ms` | **≤ 55–80 ms** (with tight Wi-Fi burst + OWD control) |
| Post-stall first fresh presentation | Unmeasured | Unmeasured | **≤ 100 ms** after verified path recovery |
| Focus-area exact text after motion stops | `2.28 s` | `2.27 s` (`2.15 s` hold + `122 ms`) | **≤ 250–400 ms** on proven headroom |
| Real-desktop idle Host CPU & airtime | `240–291%` · `8–11 Mbit/s` | `34–41%` steady (`186%` on `maybeEmitScroll` bug) | **≤ 25–35% CPU · ≤ 2 Mbit/s** |
| Connect to first usable picture (matching mode) | `1,029 ms` | `1,094 ms` | **≤ 350–500 ms** |
