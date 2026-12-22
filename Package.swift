// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Yawn",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "YawnCore"),                                   // rules and shared types, no side effects
        .target(name: "YawnAgents", dependencies: ["YawnCore"]),     // is Claude Code or Codex working?
        .executableTarget(name: "YawnHook"),                         // tiny command the agents' hooks run
        .target(name: "YawnPower", dependencies: ["YawnCore"]),      // keeps the Mac awake or lets it sleep
        .target(name: "YawnLink", dependencies: ["YawnCore"]),       // connection to the relay, pairing with the iPhone
        .target(name: "YawnMac", dependencies: ["YawnCore"]),        // lid, battery and heat
        .executableTarget(name: "YawnHelper"),                       // root helper, installed with the user's password
        .target(name: "YawnUI", dependencies: ["YawnCore"]),         // menu bar, setup and settings
        .executableTarget(name: "Yawn", dependencies: ["YawnCore", "YawnAgents", "YawnPower", "YawnUI", "YawnLink", "YawnMac"]),
        .testTarget(name: "YawnCoreTests", dependencies: ["YawnCore"]),
        .testTarget(name: "YawnAgentsTests", dependencies: ["YawnAgents"]),
        .testTarget(name: "YawnPowerTests", dependencies: ["YawnPower"]),
        .testTarget(name: "YawnLinkTests", dependencies: ["YawnLink"]),
        .testTarget(name: "YawnMacTests", dependencies: ["YawnMac"]),
        .testTarget(name: "YawnUITests", dependencies: ["YawnUI"]),
        .testTarget(name: "YawnTests", dependencies: ["Yawn", "YawnLink", "YawnPower"]),
    ]
)
