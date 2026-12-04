// swift-tools-version: 6.4
// SillDerived — the iPhone Duo's posture rules, the Aa text-scale control, the Mac Host's per-window Aa
// sizing and restore, Mac menu bar forwarding and the Privacy Curtain, derived from Sill.
//
// Licensed under the Apache License, Version 2.0 (see LICENSE). Portions derived from Sill
// (https://github.com/Saffsanity/sill @16a7d44), Copyright 2026 Noah Saffer (see NOTICE).
//
// Independent on purpose: no vendor/glassact, no DarkoAudio, no DarkoKit. The app targets glue them
// together (DarkoKit never depends on this package).
import PackageDescription

// The same bar as the rest of darko-display's packages: Swift 6 language mode, Swift 7-track
// features, and every warning an error, so "zero warnings" is enforced by the build.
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
    name: "SillDerived",
    platforms: [.macOS("14.4"), .iOS("27.0")],
    products: [
        // The Duo's poses and layout rules (pure, everywhere), and the iOS 27.1 hinge and fold reader
        // that feeds them (`#if os(iOS)`).
        .library(name: "SillPosture", targets: ["SillPosture"]),
        // Aa's detents, labels and gating. Foundation only.
        .library(name: "SillTextScale", targets: ["SillTextScale"]),
        // The Aa ruler: its arithmetic everywhere, the SwiftUI control on iOS.
        .library(name: "SillTextScaleUI", targets: ["SillTextScaleUI"]),
        // Per-window Aa on the Mac Host: Sill's Accessibility window sizing and restore, its stage
        // (an extended virtual display supplied by the app's glue), a persistent crash-recovery
        // ledger and the orchestrator. macOS only (`#if os(macOS)`; empty elsewhere). System
        // frameworks only: no GlassAct, no ScreenCaptureKit, no DarkoKit.
        .library(name: "SillWindowResize", targets: ["SillWindowResize"]),
        // Mac menu bar forwarding, Host side: Sill's lazy Accessibility menu reads and presses behind a
        // MenuReading protocol (the live AXMenuReader is macOS only), the pure format and policy, and the
        // one-subscriber mirror. Builds everywhere; Foundation and ApplicationServices only.
        .library(name: "SillMenuMirror", targets: ["SillMenuMirror"]),
        // Mac menu bar forwarding, Viewer side: the pure menu state, the window focus rule, and (iOS) the
        // UIKit deferred menus and the iPadOS menu bar insertion, against a neutral MacMenuSource.
        .library(name: "SillMenuUI", targets: ["SillMenuUI"]),
        // The Privacy Curtain: the pure state machine everywhere; the black windows, the pointer hide and
        // the hang watchdog on macOS. AppKit and CoreGraphics only: no ScreenCaptureKit, no GlassAct.
        .library(name: "SillPrivacyCurtain", targets: ["SillPrivacyCurtain"]),
    ],
    targets: [
        .target(name: "SillPosture", swiftSettings: strictLibrary),
        .target(name: "SillTextScale", swiftSettings: strictLibrary),
        .target(name: "SillTextScaleUI", dependencies: ["SillTextScale"], swiftSettings: strictLibrary),
        .target(name: "SillWindowResize", swiftSettings: strictLibrary),
        .target(name: "SillMenuMirror", swiftSettings: strictLibrary),
        .target(name: "SillMenuUI", swiftSettings: strictLibrary),
        .target(name: "SillPrivacyCurtain", swiftSettings: strictLibrary),
        .testTarget(name: "SillDerivedTests",
                    dependencies: ["SillPosture", "SillTextScale", "SillTextScaleUI", "SillWindowResize",
                                   "SillMenuMirror", "SillMenuUI", "SillPrivacyCurtain"],
                    swiftSettings: strict),
    ],
    swiftLanguageModes: [.v6]
)
