// swift-tools-version: 6.4
// DarkoAudio — the Mac's sound for darko-display: wire, codec, Host capture and Viewer playout.
//
// Licensed under the Apache License, Version 2.0 (see LICENSE). Portions derived from Sill
// (https://github.com/Saffsanity/sill @16a7d44), Copyright 2026 Noah Saffer (see NOTICE).
//
// Independent of vendor/glassact on purpose: no GlassAct import, no Rust link, no unsafeFlags. DarkoCore
// bridges the two (its DarkoStreamMessage wraps `AudioStreamMessage`; `AudioPacketSink` is implemented
// over `QUICTransport.sendDarkoStream`).
import PackageDescription

// The same bar as vendor/glassact: Swift 6 language mode, Swift 7-track features, and every warning an
// error, so "zero warnings" is enforced by the build rather than by review.
let strict: [SwiftSetting] = [
    .enableUpcomingFeature("MemberImportVisibility"),
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("ImmutableWeakCaptures"),
    .treatAllWarnings(as: .error),
]
// Libraries make every import internal unless declared `public import`.
let strictLibrary: [SwiftSetting] = strict + [
    .enableUpcomingFeature("InternalImportsByDefault"),
]

let package = Package(
    name: "DarkoAudio",
    platforms: [.macOS("14.4"), .iOS("27.0")],
    products: [
        .library(name: "DarkoAudioWire", targets: ["DarkoAudioWire"]),
        .library(name: "DarkoAudioCodec", targets: ["DarkoAudioCodec"]),
        // Pure parts (packetizer, pipeline, test tone) build everywhere; ScreenCaptureKit capture and
        // the lock monitor are macOS only (`#if os(macOS)`).
        .library(name: "DarkoAudioHost", targets: ["DarkoAudioHost"]),
        .library(name: "DarkoAudioPlayout", targets: ["DarkoAudioPlayout"]),
    ],
    targets: [
        // AUDIO_FORMAT / AUDIO_PACKETS on the darko stream: binary, little-endian, strictly bounded.
        // Foundation only.
        .target(name: "DarkoAudioWire", swiftSettings: strictLibrary),
        // AAC-ELD through AudioToolbox: the Host's encoder and the Viewer's decoder. Knows nothing of
        // the wire.
        .target(name: "DarkoAudioCodec", swiftSettings: strictLibrary),
        .target(name: "DarkoAudioHost", dependencies: ["DarkoAudioWire", "DarkoAudioCodec"], swiftSettings: strictLibrary),
        .target(name: "DarkoAudioPlayout", dependencies: ["DarkoAudioWire", "DarkoAudioCodec"], swiftSettings: strictLibrary),
        .testTarget(name: "DarkoAudioTests",
                    dependencies: ["DarkoAudioWire", "DarkoAudioCodec", "DarkoAudioHost", "DarkoAudioPlayout"],
                    swiftSettings: strict),
    ],
    swiftLanguageModes: [.v6]
)
