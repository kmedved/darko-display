# darko-display: generate, build and test. `just` lists the recipes.
#
# Requirements: Xcode 27.2, XcodeGen 2.49+ (brew install xcodegen), just, Rust through rustup with the
# aarch64-apple-darwin, aarch64-apple-ios and aarch64-apple-ios-sim targets (vendor/glassact/scripts/build-rust adds
# a missing one), Go 1.24+ (brew install go) for DarkoICE, and Node 22.12+ for the signaling Worker's tests.
# Everything builds unsigned; Config/Signing.xcconfig says how to sign with your own team.

set shell := ["bash", "-euo", "pipefail", "-c"]

# rustup's cargo for every recipe: DarkoEngine's tests link Glass Act's Rust library, and build-rust needs cargo.
export PATH := env_var("HOME") + "/.cargo/bin:" + env_var("PATH")

project := "DarkoDisplay.xcodeproj"
derived := ".build/dd"
results := ".build/results"
ios_os := env_var_or_default("DARKO_IOS_OS", "27.2")

# List the recipes
default:
    @just --list --unsorted

# DarkoICE.xcframework (Go/DarkoICE) into Packages/DarkoRelay/Binaries if stale; SwiftPM checks it when resolving
ice:
    ./scripts/build-ice.sh --if-needed

# Generate DarkoDisplay.xcodeproj from project.yml (git-ignored; rerun after adding a file or bumping vendor/glassact)
gen: ice
    xcodegen generate

# Glass Act's Rust static library for this Mac (vendor/glassact/.build/rust), which the packages' tests link
rust:
    cd vendor/glassact && scripts/build-rust

# The Swift packages' tests on this Mac: DarkoKit, SillDerived, DarkoAudio, DarkoEngine, DarkoDirect (real QUIC on loopback)
test-logic: rust
    swift test --package-path Packages/DarkoKit
    swift test --package-path Packages/SillDerived
    swift test --package-path Packages/DarkoAudio
    swift test --package-path Packages/DarkoEngine
    swift test --package-path Packages/DarkoDirect

# DarkoRelay's tests on this Mac (links DarkoICE.xcframework and Glass Act's Rust library)
test-relay: ice rust
    swift test --package-path Packages/DarkoRelay

# Go/DarkoICE's tests (the C API, sessions and a local TURN relay) under the race detector
test-ice:
    cd Go/DarkoICE && go test -race ./...

# Server/SignalingWorker: type-check, then its vitest suite (npm ci first when node_modules is missing)
test-worker:
    cd Server/SignalingWorker && { [ -d node_modules ] || npm ci; } && npm run typecheck && npx vitest run

# vendor/glassact: its fast suite (ScreenCaptureUpdateTests included), then the fork's Darko tests in full (DarkoStreamTests and QUICSessionTakeoverTests are real QUIC, not in the fast lane)
test-glassact: rust
    cd vendor/glassact && GLASSACT_FAST=1 swift test
    cd vendor/glassact && swift test --filter 'DarkoWireTests|DarkoFidelityTests|DarkoStreamTests|QUICSessionTakeoverTests|ReplayAddressTests|QUICAddressSpoofTests|SignInQUICTests'

# Darko Host and Darko Viewer: Debug, arm64, unsigned → .build/dd/Build/Products/Debug/
build-mac *ARGS: gen
    for scheme in DarkoHost DarkoViewer; do \
        echo "== $scheme"; \
        xcodebuild build -quiet -project {{project}} -scheme "$scheme" -configuration Debug \
            -destination 'platform=macOS,arch=arm64' -derivedDataPath {{derived}} \
            CODE_SIGNING_ALLOWED=NO {{ARGS}}; \
    done

# DarkoDisplayTests on iPhone Duo, iPhone 18 Pro and iPad Pro 13-inch (M5) at once (scripts/test-ios.sh)
test-ios *ARGS: ice
    scripts/test-ios.sh {{ARGS}}

# DarkoDisplayUITests (launch smoke tests) on iPhone Duo → .build/results/ios-ui.xcresult
test-ios-ui *ARGS: gen
    rm -rf {{results}}/ios-ui.xcresult
    mkdir -p {{results}}
    xcodebuild test -project {{project}} -scheme DarkoDisplayUITests \
        -destination 'platform=iOS Simulator,name=iPhone Duo,OS={{ios_os}}' \
        -derivedDataPath {{derived}} -resultBundlePath {{results}}/ios-ui.xcresult \
        CODE_SIGNING_ALLOWED=NO {{ARGS}}

# Everything above, in order
test-all: test-ice test-worker test-logic test-relay test-glassact build-mac test-ios test-ios-ui

# Move vendor/glassact to REF (default: the fork branch's tip on origin), check the Host and Viewer plists, regenerate
bump-glassact REF="origin/darko-v26.12.0": ice
    git -C vendor/glassact fetch origin
    git -C vendor/glassact checkout --detach {{REF}}
    # Config/InfoPlists/DarkoHost-Info.plist mirrors upstream's Host-Info.plist key for key, plus GlassActAppFolder.
    @diff <(grep -o '<key>[^<]*</key>' vendor/glassact/Apps/Host-Info.plist | sort) \
        <(grep -o '<key>[^<]*</key>' Config/InfoPlists/DarkoHost-Info.plist | grep -v GlassActAppFolder | sort) \
        || { echo "error: vendor/glassact/Apps/Host-Info.plist's keys changed: update Config/InfoPlists/DarkoHost-Info.plist" >&2; exit 1; }
    # Config/InfoPlists/DarkoViewer-Info.plist mirrors upstream's Viewer-Info.plist key for key (plus _darko-p2p._udp and GlassActAppFolder).
    @diff <(grep -o '<key>[^<]*</key>' vendor/glassact/Apps/Viewer-Info.plist | sort) \
        <(grep -o '<key>[^<]*</key>' Config/InfoPlists/DarkoViewer-Info.plist | grep -v GlassActAppFolder | sort) \
        || { echo "error: vendor/glassact/Apps/Viewer-Info.plist's keys changed: update Config/InfoPlists/DarkoViewer-Info.plist" >&2; exit 1; }
    xcodegen generate
    @git -C vendor/glassact log --oneline -1
    @echo "vendor/glassact moved. Next: just test-all, then commit the submodule pointer."
