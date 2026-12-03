# darko-display: generate, build and test. `just` lists the recipes.
#
# Requirements: Xcode 27.2, XcodeGen 2.49+ (brew install xcodegen), just, and Rust through rustup with the
# aarch64-apple-darwin, aarch64-apple-ios and aarch64-apple-ios-sim targets (vendor/glassact/scripts/build-rust adds
# a missing one). Everything builds unsigned; Config/Signing.xcconfig says how to sign with your own team.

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

# Generate DarkoDisplay.xcodeproj from project.yml (git-ignored; rerun after adding a file or bumping vendor/glassact)
gen:
    xcodegen generate

# Glass Act's Rust static library for this Mac (vendor/glassact/.build/rust), which the packages' tests link
rust:
    cd vendor/glassact && scripts/build-rust

# The four Swift packages' tests on this Mac: DarkoKit, SillDerived, DarkoAudio, DarkoEngine
test-logic: rust
    swift test --package-path Packages/DarkoKit
    swift test --package-path Packages/SillDerived
    swift test --package-path Packages/DarkoAudio
    swift test --package-path Packages/DarkoEngine

# vendor/glassact: its fast suite, then the fork's Darko tests in full (DarkoStreamTests is real QUIC, not in the fast lane)
test-glassact: rust
    cd vendor/glassact && GLASSACT_FAST=1 swift test
    cd vendor/glassact && swift test --filter 'DarkoWireTests|DarkoFidelityTests|DarkoStreamTests'

# Darko Host and Darko Viewer: Debug, arm64, unsigned → .build/dd/Build/Products/Debug/
build-mac *ARGS: gen
    for scheme in DarkoHost DarkoViewer; do \
        echo "== $scheme"; \
        xcodebuild build -quiet -project {{project}} -scheme "$scheme" -configuration Debug \
            -destination 'platform=macOS,arch=arm64' -derivedDataPath {{derived}} \
            CODE_SIGNING_ALLOWED=NO {{ARGS}}; \
    done

# DarkoDisplayTests on iPhone Duo, iPhone 18 Pro and iPad Pro 13-inch (M5) at once (scripts/test-ios.sh)
test-ios *ARGS:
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
test-all: test-logic test-glassact build-mac test-ios test-ios-ui

# Move vendor/glassact to REF (default: the fork branch's tip on origin), check the Host plist, regenerate
bump-glassact REF="origin/darko-v26.12.0":
    git -C vendor/glassact fetch origin
    git -C vendor/glassact checkout --detach {{REF}}
    # Config/InfoPlists/DarkoHost-Info.plist mirrors upstream's Host-Info.plist key for key, plus GlassActAppFolder.
    @diff <(grep -o '<key>[^<]*</key>' vendor/glassact/Apps/Host-Info.plist | sort) \
        <(grep -o '<key>[^<]*</key>' Config/InfoPlists/DarkoHost-Info.plist | grep -v GlassActAppFolder | sort) \
        || { echo "error: vendor/glassact/Apps/Host-Info.plist's keys changed: update Config/InfoPlists/DarkoHost-Info.plist" >&2; exit 1; }
    xcodegen generate
    @git -C vendor/glassact log --oneline -1
    @echo "vendor/glassact moved. Next: just test-all, then commit the submodule pointer."
