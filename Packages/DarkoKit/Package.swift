// swift-tools-version: 6.0
// DarkoKit: darko-display's own pure Swift code (MIT), plus the Duo Desktop–derived parts (MIT, Ben Thompson).
// No dependency on vendor/glassact, SillDerived or DarkoAudio, so `swift test` never needs the Rust library.
import PackageDescription

let strict: [SwiftSetting] = [
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("MemberImportVisibility"),
]

let package = Package(
    name: "DarkoKit",
    platforms: [.macOS("14.4"), .iOS("27.0")],
    products: [
        .library(name: "DarkoCore", targets: ["DarkoCore"]),
        .library(name: "DuoDerived", targets: ["DuoDerived"]),
        .library(name: "DarkoSync", targets: ["DarkoSync"]),
    ],
    targets: [
        .target(name: "DarkoCore", swiftSettings: strict),
        .target(name: "DuoDerived", dependencies: ["DarkoCore"], swiftSettings: strict),
        .target(name: "DarkoSync", dependencies: ["DarkoCore"], swiftSettings: strict),
        .testTarget(name: "DarkoCoreTests", dependencies: ["DarkoCore"], swiftSettings: strict),
        .testTarget(name: "DuoDerivedTests", dependencies: ["DuoDerived", "DarkoCore"], swiftSettings: strict),
        .testTarget(name: "DarkoSyncTests", dependencies: ["DarkoSync", "DarkoCore"], swiftSettings: strict),
    ],
    swiftLanguageModes: [.v6]
)
