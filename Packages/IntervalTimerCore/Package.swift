// swift-tools-version: 6.2
import PackageDescription

// Code shared by the iOS/macOS app and the watchOS app: SwiftData models and
// migrations, workout playback, workout recording, and small utilities.
//
// Settings mirror the app targets (Swift 5 language mode, MainActor default
// isolation, approachable concurrency) so code behaves the same as it did
// when it lived in the apps.
let settings: [SwiftSetting] = [
    .swiftLanguageMode(.v5),
    .defaultIsolation(MainActor.self),
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    .enableUpcomingFeature("InferIsolatedConformances"),
    .enableUpcomingFeature("MemberImportVisibility"),
]

let package = Package(
    name: "IntervalTimerCore",
    platforms: [
        .iOS(.v18),
        .macOS(.v14),
        .watchOS(.v10),
        .visionOS(.v1),
    ],
    products: [
        .library(name: "IntervalTimerCore", targets: ["IntervalTimerCore"]),
    ],
    targets: [
        .target(name: "IntervalTimerCore", swiftSettings: settings),
        .testTarget(
            name: "IntervalTimerCoreTests",
            dependencies: ["IntervalTimerCore"],
            swiftSettings: settings
        ),
    ]
)
