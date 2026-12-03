# Third-Party Notices & Attributions

`darko-display` builds on and reuses design/code from the following open-source projects:

- **Glass Act** (`https://github.com/brianmario/glassact`) — MIT License, Copyright (c) 2026 Brian Lopez.
  - Bundled third-party codecs inside Glass Act include `libwebp` (BSD-3-Clause), `libaom` (BSD-2-Clause + Alliance for Open Media Patent License 1.0), `av1gpu`-derived AV1 code (BSD-2-Clause), and `Sparkle` (MIT). See `vendor/glassact/ThirdParty/THIRD_PARTY.md`.
- **Duo Desktop** (`https://github.com/Stratechery/duo-desktop`) — MIT License, Copyright (c) 2026 Ben Thompson.
- **Sill** (`https://github.com/Saffsanity/sill`) — Apache License 2.0, Copyright 2026 Noah Saffer. Sill-derived code lives only in two isolated Apache-2.0 packages, `Packages/DarkoAudio` and `Packages/SillDerived`, each with its own `LICENSE` and `NOTICE`; every derived file keeps Sill's copyright notice and states its modifications.
  - Elsewhere, behavior is only modeled on Sill, with no Sill code copied: e.g. `Packages/DarkoEngine/Sources/DarkoHostEngine/AudioSourcePolicy.swift` (MIT, like the rest of darko-display) follows Sill's audio source selection rules.
