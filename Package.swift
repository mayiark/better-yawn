// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Yawn",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "YawnCore"),                                   // rules and shared types, no side effects
        .testTarget(name: "YawnCoreTests", dependencies: ["YawnCore"]),
    ]
)
