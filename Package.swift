// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ScreenPair",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "ScreenPair", targets: ["ScreenPair"]),
        .executable(name: "ScreenPairBrightness", targets: ["ScreenPairBrightness"])
    ],
    targets: [
        .target(name: "ScreenPairCore"),
        .executableTarget(name: "ScreenPair", dependencies: ["ScreenPairCore"]),
        .executableTarget(name: "ScreenPairBrightness"),
        .testTarget(name: "ScreenPairBrightnessTests", dependencies: ["ScreenPairBrightness"]),
        .testTarget(name: "ScreenPairCoreTests", dependencies: ["ScreenPairCore"]),
        .testTarget(name: "ScreenPairAppTests", dependencies: ["ScreenPair", "ScreenPairCore"])
    ]
)
