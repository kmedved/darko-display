// swift-tools-version: 6.4
// SillDerived — the iPhone Duo's posture rules, the Aa text-scale control, the Mac Host's per-window Aa
// sizing and restore, Mac menu bar forwarding and the Privacy Curtain, derived from Sill.
//
// Licensed under the Apache License, Version 2.0 (see LICENSE). Portions derived from Sill
// (https://github.com/Saffsanity/sill @16a7d44), Copyright 2026 Noah Saffer (see NOTICE).
//
// Never vendor/glassact, DarkoAudio or DarkoEngine: the app targets glue them together. DarkoKit's DarkoCore (MIT)
// has the wire messages; DarkoKit never depends on this package.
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

/// The wire messages (WINDOW_AA_*, MENUBAR_*, CURTAIN_*) these targets take and answer.
let darkoCore: Target.Dependency = .product(name: "DarkoCore", package: "DarkoKit")

let package = Package(
    name: "SillDerived",
    platforms: [.macOS("14.4"), .iOS("27.0")],
    products: [
        // The Duo's poses, and the iOS 27.1 hinge and fold reader that feeds them.
        .library(name: "SillPosture", targets: ["SillPosture"]),
        // Aa's detents, labels and gating.
        .library(name: "SillTextScale", targets: ["SillTextScale"]),
        // The Aa ruler: its arithmetic everywhere, the SwiftUI control on iOS.
        .library(name: "SillTextScaleUI", targets: ["SillTextScaleUI"]),
        // Per-window Aa on the Mac Host: Accessibility window sizing and restore, the stage (an extended
        // virtual display supplied by the app's glue), a crash-recovery ledger and the orchestrator. macOS only.
        .library(name: "SillWindowResize", targets: ["SillWindowResize"]),
        // Mac menu bar forwarding, Host side: lazy Accessibility menu reads and presses behind a MenuReading
        // protocol (the live AXMenuReader is macOS only), the pure format and policy, the one-subscriber mirror.
        .library(name: "SillMenuMirror", targets: ["SillMenuMirror"]),
        // Mac menu bar forwarding, Viewer side: the pure menu state, and (iOS) the UIKit deferred menus and the
        // iPadOS menu bar insertion, against a MacMenuSource.
        .library(name: "SillMenuUI", targets: ["SillMenuUI"]),
        // The Privacy Curtain: the pure state machine everywhere; the black windows, the pointer hide and
        // the hang watchdog on macOS.
        .library(name: "SillPrivacyCurtain", targets: ["SillPrivacyCurtain"]),
    ],
    dependencies: [
        .package(path: "../DarkoKit"),
    ],
    targets: [
        .target(name: "SillPosture", swiftSettings: strictLibrary),
        .target(name: "SillTextScale", swiftSettings: strictLibrary),
        .target(name: "SillTextScaleUI", dependencies: ["SillTextScale"], swiftSettings: strictLibrary),
        .target(name: "SillWindowResize", dependencies: [darkoCore], swiftSettings: strictLibrary),
        // One clean line of text from another app, for both sides of the menus.
        .target(name: "SillText", swiftSettings: strictLibrary),
        .target(name: "SillMenuMirror", dependencies: ["SillText", darkoCore], swiftSettings: strictLibrary),
        .target(name: "SillMenuUI", dependencies: ["SillText", darkoCore], swiftSettings: strictLibrary),
        .target(name: "SillPrivacyCurtain", dependencies: [darkoCore], swiftSettings: strictLibrary),
        .testTarget(name: "SillDerivedTests",
                    dependencies: ["SillPosture", "SillTextScale", "SillTextScaleUI", "SillWindowResize",
                                   "SillMenuMirror", "SillMenuUI", "SillPrivacyCurtain", darkoCore],
                    swiftSettings: strict),
    ],
    swiftLanguageModes: [.v6]
)
