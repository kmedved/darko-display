// swift-tools-version: 6.4
// DarkoEngine — darko-display's session glue between Glass Act's engines and its own extensions (MIT).
//
// Two products, kept apart so an iOS app never links the Host's macOS-only half:
// - DarkoHostEngine (macOS): DarkoHostSession (3-mode fidelity on the engine queue, Mac audio over the darko
//   stream, the M2 extras: input freshness lease, Auto-Unlock, All Screens thumbnails on the bulk stream, the
//   per-window Aa bridge), AudioStreamSender, AudioSourcePolicy, HostUnlockService,
//   OverviewThumbnailer, DarkoStreamBulkPacer. Built on the GlassAct product, which is macOS only, so the dependency
//   is conditional and every source is `#if os(macOS)`. DuoDerived (MIT) brings the unlock typing gate and rate
//   limiter. Never SillDerived (Apache-2.0): the per-window Aa resizer is the Host app's, behind
//   `DarkoHostSession.onWindowAaSet`.
// - DarkoViewerEngine (macOS + iOS): DarkoViewerSession, attached to a ViewerController before `start()`, and the
//   models both Viewers share: the Mac's screens (MultiScreenModel) and the Privacy Curtain (PrivacyCurtainControl).
//
// vendor/glassact links its Rust static library from `.build/rust` (run `scripts/build-rust` there first). Its
// `unsafeFlags` are accepted because every dependency here is by local path. iOS builds take the library from the
// app's LIBRARY_SEARCH_PATHS (`.build/rust/iphoneos` or `iphonesimulator`), as upstream's iPad app does.
import PackageDescription

// The same bar as vendor/glassact and DarkoAudio: Swift 6 language mode, Swift 7-track features, and every warning
// an error.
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
    name: "DarkoEngine",
    platforms: [.macOS("14.4"), .iOS("27.0")],
    products: [
        .library(name: "DarkoHostEngine", targets: ["DarkoHostEngine"]),
        .library(name: "DarkoViewerEngine", targets: ["DarkoViewerEngine"]),
    ],
    dependencies: [
        .package(path: "../../vendor/glassact"),
        .package(path: "../DarkoKit"),
        .package(path: "../DarkoAudio"),
    ],
    targets: [
        .target(
            name: "DarkoHostEngine",
            dependencies: [
                .product(name: "GlassAct", package: "glassact", condition: .when(platforms: [.macOS])),
                .product(name: "DarkoCore", package: "DarkoKit"),
                .product(name: "DuoDerived", package: "DarkoKit"),
                .product(name: "DarkoAudioWire", package: "DarkoAudio"),
                .product(name: "DarkoAudioHost", package: "DarkoAudio"),
            ],
            swiftSettings: strictLibrary
        ),
        .target(
            name: "DarkoViewerEngine",
            dependencies: [
                .product(name: "GlassActViewer", package: "glassact"),
                .product(name: "DarkoCore", package: "DarkoKit"),
                .product(name: "DuoDerived", package: "DarkoKit"),
                .product(name: "DarkoAudioWire", package: "DarkoAudio"),
                .product(name: "DarkoAudioPlayout", package: "DarkoAudio"),
            ],
            swiftSettings: strictLibrary
        ),
        .testTarget(
            name: "DarkoEngineTests",
            dependencies: [
                "DarkoHostEngine",
                "DarkoViewerEngine",
                .product(name: "GlassAct", package: "glassact", condition: .when(platforms: [.macOS])),
                .product(name: "DarkoCore", package: "DarkoKit"),
                .product(name: "DuoDerived", package: "DarkoKit"),
                .product(name: "DarkoAudioWire", package: "DarkoAudio"),
                .product(name: "DarkoAudioHost", package: "DarkoAudio"),
            ],
            swiftSettings: strict
        ),
    ],
    swiftLanguageModes: [.v6]
)
