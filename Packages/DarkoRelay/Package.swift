// swift-tools-version: 6.4
// DarkoRelay — darko-display's zero-VPN internet path (MIT).
//
// - DarkoICE (binary): Pion ICE v4.4.10 as a Go c-archive (Go/DarkoICE, built into Binaries/ by
//   scripts/build-ice.sh). Its module map names the Clang module `DarkoICEC` and autolinks resolv, Security and
//   CoreFoundation, so no linker settings are needed here.
// - DarkoRelay: the signaling client (Server/SignalingWorker), the ICE packet path under Glass Act's QUIC
//   (`ICEPacketTransport: PacketTransport`), one ICE negotiation (`ICESession`), the Host's relay coordinator
//   (`RelayHost`, macOS), and the Viewers' path race (`ConnectionPathSelector`), which ranks DarkoDirect's Direct
//   Wireless links among the saved addresses.
//
// The xcframework must exist before package resolution (SwiftPM validates binary targets then), so run
// `just ice` / `scripts/build-ice.sh --if-needed` first. vendor/glassact links its Rust static library from
// `.build/rust` (`scripts/build-rust` there); iOS builds take it from LIBRARY_SEARCH_PATHS.
import PackageDescription

// The same bar as vendor/glassact, DarkoEngine and DarkoAudio: Swift 6 language mode, Swift 7-track features, and
// every warning an error.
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
    name: "DarkoRelay",
    platforms: [.macOS("14.4"), .iOS("27.0")],
    products: [
        .library(name: "DarkoRelay", targets: ["DarkoRelay"]),
    ],
    dependencies: [
        .package(path: "../../vendor/glassact"),
        .package(path: "../DarkoKit"),
        .package(path: "../DarkoDirect"),
    ],
    targets: [
        .binaryTarget(name: "DarkoICE", path: "Binaries/DarkoICE.xcframework"),
        .target(
            name: "DarkoRelay",
            dependencies: [
                "DarkoICE",
                .product(name: "GlassActViewer", package: "glassact"),
                .product(name: "DarkoSync", package: "DarkoKit"),
                .product(name: "DarkoDirect", package: "DarkoDirect"),
            ],
            swiftSettings: strictLibrary
        ),
        // glassact exports no `GlassActTransport` product: its QUICServer / QUICTransport / QUICIdentity come
        // through GlassActViewer (which contains the GlassActTransport target), the product the library links.
        .testTarget(
            name: "DarkoRelayTests",
            dependencies: [
                "DarkoRelay",
                .product(name: "DarkoTestSupport", package: "DarkoDirect"),
                .product(name: "GlassActViewer", package: "glassact"),
                .product(name: "DarkoSync", package: "DarkoKit"),
                .product(name: "DarkoDirect", package: "DarkoDirect"),
            ],
            swiftSettings: strict
        ),
    ],
    swiftLanguageModes: [.v6]
)
