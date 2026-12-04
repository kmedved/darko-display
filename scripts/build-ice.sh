#!/usr/bin/env bash
# DarkoICE: builds Go/DarkoICE (pion/ice v4 behind include/darko_ice.h) as a Go c-archive for macOS arm64, iOS
# arm64 and the arm64 iOS Simulator, checks each slice's LC_BUILD_VERSION platform with vtool, and packages
# Packages/DarkoRelay/Binaries/DarkoICE.xcframework (git-ignored). Intermediate files go to .build/darko-ice/.
#
#   scripts/build-ice.sh              rebuild
#   scripts/build-ice.sh --if-needed  skip when the xcframework exists and its inputs are unchanged
#
# SwiftPM validates binary targets when it resolves packages, before any Xcode build phase, so this runs before
# `xcodegen generate` and package resolution. Requires Go 1.24+ and Xcode with the macOS and iOS SDKs.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$ROOT/Go/DarkoICE"
OUT="$ROOT/.build/darko-ice"
XCF="$ROOT/Packages/DarkoRelay/Binaries/DarkoICE.xcframework" # inside the package: SwiftPM's binary-target rule
STAMP="$OUT/.stamp"

if_needed=0
case "${1:-}" in
"") ;;
--if-needed) if_needed=1 ;;
-h | --help)
	sed -n '2,9p' "$0"
	exit 0
	;;
*)
	echo "usage: $0 [--if-needed]" >&2
	exit 2
	;;
esac

command -v go >/dev/null 2>&1 || {
	echo "error: go not found (brew install go; Go 1.24 or later)" >&2
	exit 1
}

export CGO_ENABLED=1 GOTOOLCHAIN=local GOFLAGS=-mod=readonly
export MACOSX_DEPLOYMENT_TARGET=14.4 IPHONEOS_DEPLOYMENT_TARGET=27.0

# The archives' inputs: the toolchains, this script, go.mod/go.sum, the headers and every non-test Go source.
inputs_hash() {
	{
		go version
		xcrun --sdk macosx --show-sdk-version
		xcrun --sdk iphoneos --show-sdk-version
		cat "$0"
		(
			cd "$SRC"
			find . -type f \( \( -name '*.go' ! -name '*_test.go' \) -o -name go.mod -o -name go.sum -o -path './include/*' \) |
				LC_ALL=C sort |
				while IFS= read -r file; do
					printf '%s\n' "$file"
					cat "$file"
				done
		)
	} | shasum -a 256 | cut -d' ' -f1
}

hash=$(inputs_hash)
if [[ $if_needed == 1 && -f "$XCF/Info.plist" && "$(cat "$STAMP" 2>/dev/null || true)" == "$hash" ]]; then
	echo "DarkoICE.xcframework is up to date"
	exit 0
fi

# slice NAME GOOS SDK CLANG_TARGET VTOOL_PLATFORM
slice() {
	local name=$1 goos=$2 sdk=$3 target=$4 platform=$5
	local sysroot cc dir build
	sysroot=$(xcrun --sdk "$sdk" --show-sdk-path)
	cc=$(xcrun --sdk "$sdk" -f clang)
	dir="$OUT/$name"
	rm -rf "$dir"
	mkdir -p "$dir/x"

	echo "== $name (GOOS=$goos, $target)"
	GOOS=$goos GOARCH=arm64 CC="$cc" \
		CGO_CFLAGS="-isysroot $sysroot -target $target -O2" \
		CGO_LDFLAGS="-isysroot $sysroot -target $target" \
		go build -C "$SRC" -trimpath -buildvcs=false -tags netcgo -buildmode=c-archive -ldflags="-s -w" \
		-o "$dir/libdarkoice.a" ./capi

	# Go's linker writes go.o itself and copies LC_BUILD_VERSION from the cgo objects; a wrong platform here
	# fails only later, at the app's link, so check it now. (IOS must not match IOSSIMULATOR: match the line.)
	(cd "$dir/x" && ar -x ../libdarkoice.a go.o)
	build=$(xcrun vtool -show-build "$dir/x/go.o")
	if ! grep -Eq "^[[:space:]]*platform[[:space:]]+${platform}[[:space:]]*$" <<<"$build"; then
		echo "error: $name: go.o has the wrong LC_BUILD_VERSION platform (want $platform):" >&2
		echo "$build" >&2
		exit 1
	fi
	echo "   $(awk '$1 == "platform" || $1 == "minos" || $1 == "sdk" { printf "%s %s  ", $1, $2 }' <<<"$build")"
}

slice macos-arm64 darwin macosx arm64-apple-macos14.4 MACOS
slice ios-arm64 ios iphoneos arm64-apple-ios27.0 IOS
slice ios-arm64-simulator ios iphonesimulator arm64-apple-ios27.0-simulator IOSSIMULATOR

rm -rf "$XCF"
mkdir -p "$(dirname "$XCF")"
xcodebuild -create-xcframework \
	-library "$OUT/macos-arm64/libdarkoice.a" -headers "$SRC/include" \
	-library "$OUT/ios-arm64/libdarkoice.a" -headers "$SRC/include" \
	-library "$OUT/ios-arm64-simulator/libdarkoice.a" -headers "$SRC/include" \
	-output "$XCF"
echo "$hash" >"$STAMP"
echo "DarkoICE.xcframework: $(du -sh "$XCF" | cut -f1) at ${XCF#"$ROOT"/}"
