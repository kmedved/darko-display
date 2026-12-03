#!/bin/sh
# Tier 1 headless tests (UI blueprint §14): the DarkoDisplay scheme's app-hosted unit tests on the three iOS 27.2
# simulators at once — iPhone Duo, iPhone 18 Pro, iPad Pro 13-inch (M5). Unsigned (CODE_SIGNING_ALLOWED=NO), so
# DARKO_CLOUDKIT is off and the tests use LocalHostDirectory.
#
#   scripts/test-ios.sh                      the DarkoDisplay scheme
#   scripts/test-ios.sh -only-testing:DarkoDisplayTests/LayoutTests      extra xcodebuild arguments pass through
#   DARKO_IOS_SCHEME=DarkoDisplayUITests scripts/test-ios.sh             another scheme
#
# The first simulator build runs vendor/glassact/scripts/build-rust --xcode for aarch64-apple-ios-sim.
# Results: .build/results/ios.xcresult (`xcrun xcresulttool get test-results summary --path …`).
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

SCHEME="${DARKO_IOS_SCHEME:-DarkoDisplay}"
OS="${DARKO_IOS_OS:-27.2}"
RESULTS=".build/results/ios.xcresult"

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

exec xcodebuild test \
	-project DarkoDisplay.xcodeproj \
	-scheme "$SCHEME" \
	-destination "platform=iOS Simulator,name=iPhone Duo,OS=$OS" \
	-destination "platform=iOS Simulator,name=iPhone 18 Pro,OS=$OS" \
	-destination "platform=iOS Simulator,name=iPad Pro 13-inch (M5),OS=$OS" \
	-maximum-concurrent-test-simulator-destinations 3 \
	-derivedDataPath .build/dd \
	-resultBundlePath "$RESULTS" \
	CODE_SIGNING_ALLOWED=NO \
	"$@"
