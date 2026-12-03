// swift-tools-version: 5.9
import PackageDescription

// The `OpenCircuitKit` target holds the platform-agnostic core of the iOS app: the RingConn
// frame codec (ported from desktop/opencircuit/framing.py), metric models, and the openwhoop
// analytics port. That target imports only Foundation, NO other Apple framework, so it builds
// and tests with `swift test` on the command line, without Xcode or a device. The
// CoreBluetooth / HealthKit / SwiftData glue lives in the Xcode app target and imports it.
//
// The Zepp targets are not pure: `ZeppKit` imports CommonCrypto (AES) and Security (the
// CSPRNG), and the `HelioVerify` tool imports CoreBluetooth. The app links only the
// `OpenCircuitKit` product.
//
// Localization (#397, decision 99b): `OpenCircuitKit` bundles its own Localizable.xcstrings
// (Sources/OpenCircuitKit/Resources), English is the default localization, and every user-facing
// Kit string is looked up with `bundle: .module`. `String(localized:bundle:)` is why the package
// names its platforms (iOS 17 matches the app; macOS 13 keeps `swift test` on the command line).
let package = Package(
    name: "OpenCircuitKit",
    defaultLocalization: "en",
    platforms: [.iOS(.v17), .macOS(.v13)],
    products: [
        .library(name: "OpenCircuitKit", targets: ["OpenCircuitKit"]),
        .library(name: "ZeppKit", targets: ["ZeppKit"]),
        .library(name: "ZeppAccountKit", targets: ["ZeppAccountKit"]),
        // Test-only: the simulated strap shared by ZeppKitTests and the app's OpenCircuitTests.
        .library(name: "ZeppKitTesting", targets: ["ZeppKitTesting"]),
    ],
    targets: [
        .target(name: "OpenCircuitKit", resources: [.process("Resources")]),
        // `swift test` (needs Xcode for XCTest) runs this suite.
        .testTarget(
            name: "OpenCircuitKitTests",
            dependencies: ["OpenCircuitKit"],
            resources: [.process("Fixtures")]
        ),
        // CLT-friendly verifier: `swift run RingKitVerify` works without Xcode,
        // asserting the same real-capture fixtures. Stopgap until Xcode is present.
        .executableTarget(name: "RingKitVerify", dependencies: ["OpenCircuitKit"]),
        // Zepp OS (Amazfit Helio Strap) protocol core, #215. Built ONLY from docs/ZEPP_PROTOCOL.md
        // plus public standards; the B-163 maths is ported from public-domain tiny-ECDH-c. Pure
        // Swift + CommonCrypto (Security for the CSPRNG): no CoreBluetooth, no app code.
        //
        // Debug builds compile this one target optimized. Unoptimized, a B-163 scalar multiplication
        // takes about 20 ms and one auth handshake runs six of them across the phone and the simulated
        // strap (about 120 ms). Every test that syncs through FakeZeppDevice pays that per sync, and the
        // 10-minute-grid sweeps in OpenCircuitTests run thousands of syncs. Optimized, a handshake is
        // about 3 ms. Release builds are unchanged (they are optimized already), preconditions and
        // overflow checks still trap under -O, and the target has no assert() that -O would drop.
        .target(
            name: "ZeppKit",
            dependencies: ["OpenCircuitKit"],
            swiftSettings: [.unsafeFlags(["-O"], .when(configuration: .debug))]
        ),
        // A simulated strap written from the spec (FakeZeppDevice), for tests only. Public ZeppKit
        // API only, so the app's test target can compile the same file (ios/project.yml).
        .target(name: "ZeppKitTesting", dependencies: ["ZeppKit"]),
        .testTarget(
            name: "ZeppKitTests",
            dependencies: ["ZeppKit", "OpenCircuitKit", "ZeppKitTesting"],
            exclude: ["make_b163_vectors.sh"]
        ),
        // macOS CoreBluetooth verifier for a real strap: `swift run HelioVerify --help`.
        // Thin BLE glue only; every decision lives in ZeppKit.
        .executableTarget(name: "HelioVerify", dependencies: ["ZeppKit"]),
        // HelioVerify's command-line parsing (write gating), without Bluetooth.
        .testTarget(name: "HelioVerifyTests", dependencies: ["HelioVerify"]),
        // The optional in-app key lookup: sign in to the user's own Zepp account once, read the
        // strap's key, sign out. Ported from huami-token (MIT, docs/THIRD_PARTY_NOTICES.md), NOT
        // from docs/ZEPP_PROTOCOL.md, so it stays out of ZeppKit's clean-room boundary. Foundation +
        // CommonCrypto only. The only OpenCircuit code that contacts a vendor server.
        .target(name: "ZeppAccountKit"),
        .testTarget(name: "ZeppAccountKitTests", dependencies: ["ZeppAccountKit"]),
    ]
)
