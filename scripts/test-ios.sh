#!/bin/sh
# DarkoDisplay's tests on iOS simulators: the app-hosted unit tests, on three at once by default. Unsigned
# (CODE_SIGNING_ALLOWED=NO), so DARKO_CLOUDKIT is off and the tests use LocalHostDirectory.
#
#   scripts/test-ios.sh                      the DarkoDisplay scheme
#   scripts/test-ios.sh -only-testing:DarkoDisplayTests/LayoutTests      extra xcodebuild arguments pass through
#   DARKO_IOS_SCHEME=DarkoDisplayUITests DARKO_IOS_DEVICES="iPhone Duo" scripts/test-ios.sh      another scheme, device
#
# The first simulator build runs vendor/glassact/scripts/build-rust --xcode for aarch64-apple-ios-sim.
# Results: .build/results/<scheme>.xcresult (`xcrun xcresulttool get test-results summary --path …`).
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

SCHEME="${DARKO_IOS_SCHEME:-DarkoDisplay}"
DEVICES="${DARKO_IOS_DEVICES:-iPhone Duo,iPhone 18 Pro,iPad Pro 13-inch (M5)}"
OS="${DARKO_IOS_OS:-27.2}"
RESULTS=".build/results/$SCHEME.xcresult"

# Always regenerate: XcodeGen lists source files when it generates, so a new file (or a submodule bump) is only
# built after `xcodegen generate`.
command -v xcodegen >/dev/null 2>&1 || {
	echo "error: xcodegen not found (brew install xcodegen)" >&2
	exit 1
}
xcodegen generate --quiet

# xcodebuild refuses to overwrite an existing result bundle.
rm -rf "$RESULTS"
mkdir -p .build/results

IFS=,
for device in $DEVICES; do
	set -- -destination "platform=iOS Simulator,name=$device,OS=$OS" "$@"
done
unset IFS

exec xcodebuild test \
	-project DarkoDisplay.xcodeproj \
	-scheme "$SCHEME" \
	-maximum-concurrent-test-simulator-destinations 3 \
	-derivedDataPath .build/dd \
	-resultBundlePath "$RESULTS" \
	CODE_SIGNING_ALLOWED=NO \
	"$@"
