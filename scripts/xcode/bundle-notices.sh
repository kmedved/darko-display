#!/bin/sh
# Copies every license and notice an app must carry into its bundle (UI blueprint §3.5). One script for all three
# apps (Darko Host, Darko Viewer, Darko Display), run as a "Bundle notices" build phase after compiling:
#
#   <Resources>/Acknowledgements.txt   Glass Act's Apps/Shared/Acknowledgements.txt + Licenses/darko-acknowledgements.txt.
#                                      ONE file under that exact name: upstream's AboutPanel.swift loads it, and
#                                      project.yml excludes upstream's copy so the names never clash (G15).
#   <Resources>/Licenses/*             each project's full license and notice files, under distinct names.
#   <Resources>/GLASSACT_COMMIT        the vendor/glassact commit this build used.
#
# A missing file fails the build: shipping without a notice is a license breach, not a warning.
# Outside Xcode, set SRCROOT, TARGET_BUILD_DIR and UNLOCALIZED_RESOURCES_FOLDER_PATH (or DARKO_NOTICES_DEST).
set -eu

: "${SRCROOT:?SRCROOT is not set (run from an Xcode build phase)}"
GA="$SRCROOT/vendor/glassact"
if [ -n "${DARKO_NOTICES_DEST:-}" ]; then
	DEST="$DARKO_NOTICES_DEST"
else
	: "${TARGET_BUILD_DIR:?TARGET_BUILD_DIR is not set}"
	: "${UNLOCALIZED_RESOURCES_FOLDER_PATH:?UNLOCALIZED_RESOURCES_FOLDER_PATH is not set}"
	DEST="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH"
fi

fail() {
	# Xcode shows "error: …" lines from build phases as build errors.
	echo "error: bundle-notices: $*" >&2
	exit 1
}

# copy <source> <name in Licenses/>
copy() {
	[ -f "$1" ] || fail "missing $1"
	cp -f "$1" "$DEST/Licenses/$2"
}

mkdir -p "$DEST/Licenses"

# Glass Act (MIT, Brian Lopez) and the code inside it.
copy "$GA/LICENSE" "GlassAct-LICENSE.txt"
copy "$GA/rust/av1/THIRD_PARTY_NOTICES.md" "RustAV1-THIRD_PARTY_NOTICES.md"
copy "$GA/Sources/AV1Core/LICENSE" "AV1Core-av1gpu-LICENSE.txt"
# Duo Desktop (MIT, Ben Thompson): Packages/DarkoKit's DuoDerived and DarkoSync, Apps/iOS/DuoDerived.
copy "$SRCROOT/Licenses/DuoDesktop-LICENSE.txt" "DuoDesktop-LICENSE.txt"
# Sill-derived packages (Apache-2.0, Noah Saffer): each package's own LICENSE and NOTICE (Apache-2.0 §4(a), §4(d)).
copy "$SRCROOT/Packages/SillDerived/LICENSE" "SillDerived-LICENSE.txt"
copy "$SRCROOT/Packages/SillDerived/NOTICE" "SillDerived-NOTICE.txt"
copy "$SRCROOT/Packages/DarkoAudio/LICENSE" "DarkoAudio-LICENSE.txt"
copy "$SRCROOT/Packages/DarkoAudio/NOTICE" "DarkoAudio-NOTICE.txt"
# DarkoICE.xcframework (Packages/DarkoRelay, every app): Pion (MIT), the Go runtime and golang.org/x (BSD-3-Clause +
# PATENTS), google/uuid and wlynxg/anet (BSD-3-Clause). Licenses/ keeps a copy of Go/DarkoICE's list; a stale copy
# fails the build.
GO_NOTICES="$SRCROOT/Go/DarkoICE/THIRD_PARTY_NOTICES.md"
GO_NOTICES_COPY="$SRCROOT/Licenses/Go-DarkoICE-THIRD_PARTY_NOTICES.txt"
[ -f "$GO_NOTICES" ] || fail "missing $GO_NOTICES"
cmp -s "$GO_NOTICES" "$GO_NOTICES_COPY" ||
	fail "$GO_NOTICES_COPY differs from $GO_NOTICES (cp it over after a Go dependency bump)"
copy "$GO_NOTICES_COPY" "Go-DarkoICE-THIRD_PARTY_NOTICES.txt"
# darko-display itself (MIT).
copy "$SRCROOT/LICENSE" "DarkoDisplay-LICENSE.txt"

# The merged acknowledgements: upstream's first (it opens with "# Acknowledgements"), then ours, one blank line
# between them; "# " lines are AboutPanel's headings.
UPSTREAM_ACK="$GA/Apps/Shared/Acknowledgements.txt"
DARKO_ACK="$SRCROOT/Licenses/darko-acknowledgements.txt"
[ -f "$UPSTREAM_ACK" ] || fail "missing $UPSTREAM_ACK"
[ -f "$DARKO_ACK" ] || fail "missing $DARKO_ACK"
{
	cat "$UPSTREAM_ACK"
	printf '\n'
	cat "$DARKO_ACK"
} > "$DEST/Acknowledgements.txt.tmp"
mv -f "$DEST/Acknowledgements.txt.tmp" "$DEST/Acknowledgements.txt"

# The Glass Act commit: the release stamp (Config/Version.xcconfig GLASSACT_COMMIT) when set, else the submodule's
# checked-out commit, else "unknown" (a source tarball without git).
commit="${GLASSACT_COMMIT:-}"
if [ -z "$commit" ]; then
	commit=$(git -C "$GA" rev-parse --short=12 HEAD 2>/dev/null) || commit=""
fi
printf '%s\n' "${commit:-unknown}" > "$DEST/GLASSACT_COMMIT"
