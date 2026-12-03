# darko-display

A unified, open-source remote desktop client and Mac host for **Mac → Mac**, **iPhone → Mac**, **iPhone Duo → Mac**, and **iPad → Mac**—combining **true bit-exact lossless static pixels**, **hardware-compressed video motion**, **low-latency Mac audio**, and **LAN / Tailscale / zero-VPN internet connectivity**.

Built by combining the best open-source building blocks rather than reinventing them:

- **Core engine & Mac apps:** [`brianmario/glassact`](https://github.com/brianmario/glassact) (`v26.12+`, MIT) — single-connection QUIC v1 / mTLS 1.3 transport, 64×64 lossless pixel tiles (`RAW`/`LZ4`/`LZBITMAP`/`VP8L`), hardware HEVC / Metal+Rust AV1 motion overlay, virtual displays, single-window & multi-display switching, clipboard sync, Sparkle updates, CLI/MCP.
- **iPhone & iPhone Duo ergonomics:** [`Stratechery/duo-desktop`](https://github.com/Stratechery/duo-desktop) (MIT) — Follow Pointer, off-picture trackpad & modifier key band, folded cover-screen dialog responder, Face ID / Touch ID lock & Keychain Mac auto-unlock, multi-monitor overview & edge-crossing, private iCloud host-list sync.
- **Audio & mobile-native Mac features:** [`Saffsanity/sill`](https://github.com/Saffsanity/sill) (Apache 2.0) — separate `ScreenCaptureKit` → `AudioToolbox` AAC-ELD → `AVAudioEngine` audio pipeline, iOS 27.1 `DuoPostureReader`, per-window `Aa` text scaling, Picture-in-Picture, Mac menu bar forwarding, privacy screen curtain, and USB/Direct Wireless ideas.

## Status

**Milestone 1 (daily driver: LAN & Tailscale, 3-mode fidelity, Mac audio)** — the three apps and four packages are in place and tested; see [ARCHITECTURE_PLAN.md](ARCHITECTURE_PLAN.md) §3 for the milestones and the full design.

| App | Platform | Built from |
| --- | --- | --- |
| **Darko Host** | macOS 14.4+ | Glass Act's Host sources (`vendor/glassact/Apps/{Host,Shared}`) + `Apps/MacHost` |
| **Darko Viewer** | macOS 15.5+ | Glass Act's Viewer sources (`vendor/glassact/Apps/{Viewer,Shared}`) + `Apps/MacViewer` |
| **Darko Display** | iOS 27+ (iPhone, iPhone Duo, iPad) | `Apps/iOS` + two leaf files of Glass Act's iPad app |

The Mac apps compile upstream's app sources unchanged and plug in through the fork's two extension points (`HostExtensionPoint`, `ViewerExtensionPoint`; `vendor/glassact/docs/DESIGN.md` §15). Darko apps interoperate with stock Glass Act peers: a stock Viewer or Host simply never sees darko-display's extension.

## Repository layout

```
project.yml            XcodeGen spec → DarkoDisplay.xcodeproj (generated, git-ignored)
Justfile               gen, build and test recipes (`just` lists them)
Config/                xcconfigs (project, per app, signing, version, Sparkle), entitlements, Darko Host's Info.plist
Apps/
  MacHost/             Darko Host's extension: 3-mode fidelity and Mac audio bridge, status menu
  MacViewer/           Darko Viewer's extension: fidelity picker, audio menu, iCloud host list
  iOS/                 Darko Display (SwiftUI): GlassActDerived/, DuoDerived/, Darko/
Packages/
  DarkoKit/            DarkoCore (wire, fidelity, layout), DuoDerived, DarkoSync (host directory)    MIT
  SillDerived/         SillPosture (iPhone Duo poses), SillTextScale, SillTextScaleUI (Aa)           Apache-2.0
  DarkoAudio/          DarkoAudioWire, DarkoAudioCodec (AAC-ELD), DarkoAudioHost, DarkoAudioPlayout   Apache-2.0
  DarkoEngine/         DarkoHostEngine (macOS), DarkoViewerEngine: session glue on Glass Act's engines MIT
Tests/
  DarkoDisplayTests/   app-hosted unit tests (iOS simulators)
  DarkoDisplayUITests/ launch smoke tests (iPhone Duo simulator)
scripts/
  test-ios.sh          DarkoDisplayTests on three simulators at once
  xcode/bundle-notices.sh   build phase: licenses, notices and GLASSACT_COMMIT into every app bundle
Licenses/              Duo Desktop's license and darko-display's acknowledgements (bundled into the apps)
vendor/glassact/       git submodule: kmedved/glassact, branch darko-v26.12.0 (Glass Act v26.12.0 + darko hooks)
```

## Building and testing

Requirements: Xcode 27.2, [XcodeGen](https://github.com/yonaskolb/XcodeGen) 2.49+, [just](https://github.com/casey/just), and Rust via [rustup](https://rustup.rs) with the `aarch64-apple-darwin`, `aarch64-apple-ios` and `aarch64-apple-ios-sim` targets (`vendor/glassact/scripts/build-rust` adds a missing one). The iOS tests use the iOS 27.2 simulators *iPhone Duo*, *iPhone 18 Pro* and *iPad Pro 13-inch (M5)*.

```sh
git submodule update --init       # vendor/glassact
just gen                          # project.yml → DarkoDisplay.xcodeproj (rerun after adding files)
just test-logic                   # the four Swift packages' tests on this Mac
just build-mac                    # Darko Host + Darko Viewer, Debug, arm64, unsigned → .build/dd/Build/Products/Debug/
just test-ios                     # DarkoDisplayTests on the three simulators (scripts/test-ios.sh)
just test-ios-ui                  # DarkoDisplayUITests on iPhone Duo
just test-glassact                # vendor/glassact's fast suite + the fork's Darko tests
just test-all                     # all of the above
```

Each app target runs `vendor/glassact/scripts/build-rust --xcode` before compiling (Glass Act's Rust library: AV1 and QUIC) and `scripts/xcode/bundle-notices.sh` after, so a plain Xcode build needs nothing else. Open `DarkoDisplay.xcodeproj` after `just gen` to work in Xcode; never edit the generated project, edit `project.yml` and `Config/` instead.

`just bump-glassact` moves the submodule to the fork branch's tip, checks that `Config/InfoPlists/DarkoHost-Info.plist` still matches upstream's Host plist key for key, and regenerates the project.

## Signing

Everything builds unsigned by default (the recipes pass `CODE_SIGNING_ALLOWED=NO`). To sign with your own Apple developer team, create `Config/Signing.local.xcconfig` (git-ignored):

```
DEVELOPMENT_TEAM = ABCDE12345
DARKO_BUNDLE_PREFIX = com.example.darko-display
```

With a team set, the apps switch from `Config/Entitlements/<App>-NoTeam.entitlements` to their full entitlements (keychain group, iCloud/CloudKit container `iCloud.$(DARKO_BUNDLE_PREFIX)`, push) and Swift sees `DARKO_CLOUDKIT`, which turns on the iCloud host list (unsigned builds use a local one). Use your own `DARKO_BUNDLE_PREFIX` with your own team: the default is registered to the project owner's. macOS ties Screen Recording and Device Control grants to the bundle ID and team, so keep both stable once granted. See `Config/Signing.xcconfig` and `Config/Project.xcconfig` for the details.

Darko Host keeps its identity, approvals and logs in `~/Library/Application Support/Darko Display` and `~/Library/Logs/Darko Display` (the `GlassActAppFolder` Info.plist key), apart from a stock Glass Act Host's.

## License

Original code in darko-display is released under the [MIT License](LICENSE). It builds on:

- **Glass Act** (MIT, Brian Lopez) — `vendor/glassact`, including its bundled codecs (libwebp, libaom, av1gpu-derived AV1 code) and Sparkle; see `vendor/glassact/ThirdParty/THIRD_PARTY.md`.
- **Duo Desktop** (MIT, Ben Thompson) — adapted in `Packages/DarkoKit` (DuoDerived, DarkoSync) and `Apps/iOS/DuoDerived`; each adapted file names its source.
- **Sill** (Apache-2.0, Noah Saffer) — derived code is isolated in `Packages/SillDerived` and `Packages/DarkoAudio`, each with its own `LICENSE` and `NOTICE`.

Every app bundle carries these notices: `Resources/Acknowledgements.txt` (shown in the About panel), the full license and notice texts in `Resources/Licenses/`, and `Resources/GLASSACT_COMMIT`. See [NOTICE.md](NOTICE.md) for the attribution summary.
