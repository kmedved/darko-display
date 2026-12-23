// swift-tools-version: 6.4
// DarkoDirect — darko-display's nearby links under Glass Act's QUIC (MIT).
//
// - USB: the iPhone or iPad's USB-C network interface (CDC NCM, IPv6 link-local). The Viewer finds the Host on a
//   wired interface through the `_glassact._udp` browse (`DirectLinks`) and dials it pinned to that interface
//   (`NWPacketTransport.dial`); the Host's existing QUIC listener answers.
// - Direct Wireless: peer-to-peer Wi-Fi (AWDL). The Host advertises `_darko-p2p._udp` only while idle and only when
//   the user turned it on (`DirectWirelessHost`, macOS); the Viewer browses it only while not connected.
//
// Both run Glass Act's QUIC unchanged over `NWPacketTransport: PacketTransport`. Network.framework and CryptoKit only:
// no binary targets, no code from other projects.
import PackageDescription

// The same bar as vendor/glassact, DarkoEngine, DarkoAudio and DarkoRelay: Swift 6 language mode, Swift 7-track
// features, and every warning an error.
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
    name: "DarkoDirect",
    platforms: [.macOS("14.4"), .iOS("27.0")],
    products: [
        .library(name: "DarkoDirect", targets: ["DarkoDirect"]),
        // For test targets only.
        .library(name: "DarkoTestSupport", targets: ["DarkoTestSupport"]),
    ],
    dependencies: [
        .package(path: "../../vendor/glassact"),
        .package(path: "../DarkoKit"),
    ],
    targets: [
        // glassact exports no `GlassActTransport` product: `PacketTransport`, `QUICServer` and `QUICTransport` come
        // through GlassActViewer (which contains the GlassActTransport target).
        .target(
            name: "DarkoDirect",
            dependencies: [
                .product(name: "GlassActViewer", package: "glassact"),
                .product(name: "DarkoSync", package: "DarkoKit"),
            ],
            swiftSettings: strictLibrary
        ),
        .target(
            name: "DarkoTestSupport",
            dependencies: [.product(name: "GlassActViewer", package: "glassact")],
            path: "Tests/DarkoTestSupport",
            swiftSettings: strictLibrary
        ),
        .testTarget(
            name: "DarkoDirectTests",
            dependencies: [
                "DarkoDirect",
                "DarkoTestSupport",
                .product(name: "GlassActViewer", package: "glassact"),
                .product(name: "DarkoSync", package: "DarkoKit"),
            ],
            swiftSettings: strict
        ),
    ],
    swiftLanguageModes: [.v6]
)
