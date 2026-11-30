// swift-tools-version: 6.2
import PackageDescription

let strictConcurrency: [SwiftSetting] = [
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    .enableUpcomingFeature("InferIsolatedConformances"),
]

let package = Package(
    name: "HermesSpeech",
    platforms: [
        .iOS("27.0"),
        .macOS("27.0"),
    ],
    products: [
        .library(name: "HermesSpeech", targets: ["HermesSpeech"])
    ],
    dependencies: [
        .package(path: "../HermesKit")
    ],
    targets: [
        .target(
            name: "HermesSpeech",
            dependencies: [.product(name: "HermesVoice", package: "HermesKit")],
            swiftSettings: strictConcurrency
        ),
        .testTarget(
            name: "HermesSpeechTests",
            dependencies: ["HermesSpeech"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
