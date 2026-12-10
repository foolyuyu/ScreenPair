// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ScreenPair",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "ScreenPair", targets: ["ScreenPair"])
    ],
    targets: [
        .target(name: "ScreenPairCore"),
        .executableTarget(name: "ScreenPair", dependencies: ["ScreenPairCore"]),
        .testTarget(name: "ScreenPairCoreTests", dependencies: ["ScreenPairCore"]),
        .testTarget(name: "ScreenPairAppTests", dependencies: ["ScreenPair", "ScreenPairCore"])
    ]
)
