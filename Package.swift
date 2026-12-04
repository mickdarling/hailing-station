// swift-tools-version: 6.0
import PackageDescription

let strict: [SwiftSetting] = [
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("InternalImportsByDefault"),
]

let package = Package(
    name: "Hail",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        // Frame protocol shared by the terminal and the host daemon (#2). Foundation only, no dependencies.
        .library(name: "HailProtocol", targets: ["HailProtocol"]),
        // Terminal logic: protocols for every module (#3), implementations arrive per issue.
        .library(name: "HailCore", targets: ["HailCore"]),
        .library(name: "HailAEC3Canceller", targets: ["HailAEC3Canceller"]),
        // Host daemon library (#10) and its executable.
        .library(name: "HailDaemonKit", targets: ["HailDaemonKit"]),
        .executable(name: "haild", targets: ["haild"]),
        // Canonical example frames plus the checked-in JSON copies as a resource bundle. Test targets and the
        // generator depend on it; the app and haild do not ship it (#2, #28).
        .library(name: "HailProtocolFixtures", targets: ["HailProtocolFixtures"]),
        // Writes fixtures/frames/*.json and the schema from HailProtocolFixtures; CI fails on drift (#28).
        .executable(name: "hail-protocol-gen", targets: ["hail-protocol-gen"]),
    ],
    targets: [
        .binaryTarget(
            name: "HailAEC3",
            url: "https://github.com/mickdarling/hailing-station/releases/download/aec3-v1-daa2350f/HailAEC3.xcframework.zip",
            checksum: "daa2350fbe527534cd13a6215fbe40e68b654e09c99010daefd3c43cad716920"
        ),
        .testTarget(name: "HailAEC3LinkTests", dependencies: ["HailAEC3"], swiftSettings: strict),
        .target(name: "HailAEC3Canceller", dependencies: ["HailCore", "HailAEC3"], swiftSettings: strict),
        .testTarget(name: "HailAEC3CancellerTests", dependencies: ["HailAEC3Canceller", "HailCore"],
                    swiftSettings: strict),

        .target(name: "HailProtocol", swiftSettings: strict),
        .target(
            name: "HailProtocolFixtures", dependencies: ["HailProtocol"],
            resources: [.copy("../../fixtures/frames"), .copy("../../fixtures/invalid")], swiftSettings: strict
        ),
        .testTarget(
            name: "HailProtocolTests", dependencies: ["HailProtocol", "HailProtocolFixtures"], swiftSettings: strict
        ),

        // Test-only helpers shared by test targets, such as the CI stall watchdog (#704). Nothing ships it.
        .target(name: "HailTestSupport", path: "Tests/HailTestSupport", swiftSettings: strict),

        .target(name: "HailCore", dependencies: ["HailProtocol"], swiftSettings: strict),
        // Isolate the mounted Talk view from HailCoreTests' same-named, storage-only lifecycle fixture.
        .target(name: "StationTalkTestSupport", dependencies: ["HailCore"],
                path: "Tests/StationTalkTestSupport", swiftSettings: strict),
        .testTarget(name: "HailCoreTests", dependencies: ["HailCore", "HailTestSupport", "StationTalkTestSupport"],
                    swiftSettings: strict),

        .target(name: "HailDaemonKit", dependencies: ["HailProtocol"], swiftSettings: strict),
        .testTarget(
            name: "HailDaemonKitTests", dependencies: ["HailDaemonKit", "HailTestSupport"], swiftSettings: strict
        ),
        .executableTarget(name: "haild", dependencies: ["HailDaemonKit", "HailCore"], swiftSettings: strict),
        .testTarget(name: "HailCoachingCommandTests", dependencies: ["haild", "HailCore"], swiftSettings: strict),
        .executableTarget(
            name: "hail-protocol-gen", dependencies: ["HailProtocol", "HailProtocolFixtures"], swiftSettings: strict
        ),
    ],
    swiftLanguageModes: [.v6]
)
