# Third-Party Notices & Attributions

`darko-display` builds on and reuses design/code from the following open-source projects:

- **Glass Act** (`https://github.com/brianmario/glassact`) — MIT License, Copyright (c) 2026 Brian Lopez.
  - Bundled third-party codecs inside Glass Act include `libwebp` (BSD-3-Clause), `libaom` (BSD-2-Clause + Alliance for Open Media Patent License 1.0), `av1gpu`-derived AV1 code (BSD-2-Clause), and `Sparkle` (MIT). See `vendor/glassact/ThirdParty/THIRD_PARTY.md`.
- **Duo Desktop** (`https://github.com/Stratechery/duo-desktop`) — MIT License, Copyright (c) 2026 Ben Thompson.
- **Sill** (`https://github.com/Saffsanity/sill`) — Apache License 2.0, Copyright 2026 Noah Saffer. Sill-derived code lives only in two isolated Apache-2.0 packages, `Packages/DarkoAudio` and `Packages/SillDerived`, each with its own `LICENSE` and `NOTICE`; every derived file keeps Sill's copyright notice, names the Sill file it came from and says that darko-display modified it.
  - `Packages/SillDerived`'s `SillWindowResize` target (the Mac Host's per-window Aa: Sill's window sizing, staging and restore, plus a persistent ledger and orchestrator written for darko-display) is Apache-2.0 too, imports only system frameworks and DarkoKit's `DarkoCore` (MIT, the wire messages), and is linked by Darko Host alone. Its derived files are listed in `Packages/SillDerived/NOTICE`.
  - Elsewhere, behavior is only modeled on Sill, with no Sill code copied: e.g. `Packages/DarkoEngine/Sources/DarkoHostEngine/AudioSourcePolicy.swift` (MIT, like the rest of darko-display) follows Sill's audio source selection rules.
- **Pion** (`https://github.com/pion`) — MIT License, Copyright (c) The Pion community. `Go/DarkoICE` wraps `pion/ice/v4` v4.4.10 (with `pion/dtls/v3`, `pion/stun/v4`, `pion/transport/v5`, `pion/turn/v5`, `pion/logging`, `pion/mdns/v2` and `pion/randutil`) behind a C API, built by `scripts/build-ice.sh` into `DarkoICE.xcframework` for `Packages/DarkoRelay`, which all three apps link.
- **Go** (`https://go.dev`) — the Go runtime and standard library (go1.27.4) and `golang.org/x/crypto`, `golang.org/x/net`, `golang.org/x/sys` and `golang.org/x/time`: BSD-3-Clause, Copyright 2009 The Go Authors, with Google's Additional IP Rights Grant (Patents). Statically linked into `DarkoICE.xcframework`.
- **google/uuid** (`https://github.com/google/uuid`) v1.6.0 — BSD-3-Clause, Copyright (c) 2009,2014 Google Inc.
- **wlynxg/anet** (`https://github.com/wlynxg/anet`) v0.0.5 — BSD-3-Clause, Copyright (c) 2023, wlynxg.
  - Every module linked into `DarkoICE.xcframework`, with its version and verbatim license text, is listed in `Go/DarkoICE/THIRD_PARTY_NOTICES.md`; the apps bundle a copy as `Licenses/Go-DarkoICE-THIRD_PARTY_NOTICES.txt`.
