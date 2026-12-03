# darko-display

A unified, open-source remote desktop client and Mac host for **Mac → Mac**, **iPhone → Mac**, **iPhone Duo → Mac**, and **iPad → Mac**—combining **true bit-exact lossless static pixels**, **hardware-compressed video motion**, **low-latency Mac audio**, and **LAN / Tailscale / zero-VPN internet connectivity**.

Built by combining the best open-source building blocks rather than reinventing them:

- **Core engine & Mac apps:** [`brianmario/glassact`](https://github.com/brianmario/glassact) (`v26.12+`, MIT) — single-connection QUIC v1 / mTLS 1.3 transport, 64×64 lossless pixel tiles (`RAW`/`LZ4`/`LZBITMAP`/`VP8L`), hardware HEVC / Metal+Rust AV1 motion overlay, virtual displays, single-window & multi-display switching, clipboard sync, Sparkle updates, CLI/MCP.
- **iPhone & iPhone Duo ergonomics:** [`Stratechery/duo-desktop`](https://github.com/Stratechery/duo-desktop) (MIT) — Follow Pointer, off-picture trackpad & modifier key band, folded cover-screen dialog responder, Face ID / Touch ID lock & Keychain Mac auto-unlock, multi-monitor overview & edge-crossing, private iCloud host-list sync.
- **Audio & mobile-native Mac features:** [`Saffsanity/sill`](https://github.com/Saffsanity/sill) (Apache 2.0) — separate `ScreenCaptureKit` → `AudioToolbox` AAC-ELD → `AVAudioEngine` audio pipeline, iOS 27.1 `DuoPostureReader`, per-window `Aa` text scaling, Picture-in-Picture, Mac menu bar forwarding, privacy screen curtain, and USB/Direct Wireless ideas.

## Status

Architecture consensus finalized — see [ARCHITECTURE_PLAN.md](ARCHITECTURE_PLAN.md) for the full design, source-verified trade-offs, and phased Milestones 1–3.

## Repository Layout

- `ARCHITECTURE_PLAN.md` — Consensus architecture, networking design, and milestone roadmap.
- `vendor/glassact/` — Git submodule pinned to `brianmario/glassact` (`v26.12.0`), to be switched to our fork branch when engine hooks begin.
- `NOTICE.md` — Third-party licenses and upstream attributions.

## License

Original code in `darko-display` is released under the [MIT License](LICENSE). See [NOTICE.md](NOTICE.md) for upstream MIT, Apache 2.0, and bundled codec notices.
