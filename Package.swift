// swift-tools-version: 6.0
import PackageDescription

// Sparkle installs new versions of Yawn. Only scripts/make-app.sh asks for it, after fetching and checking it. Everything
// else, "swift build" and the tests included, does without and downloads nothing.
let updates = Context.environment["YAWN_UPDATES"] == "1"

let package = Package(
    name: "Yawn",
    platforms: [.macOS(.v14)],
    targets: [
        // YawnHelper runs as root, so it depends on nothing else here. YawnPower and YawnPowerTests need some of its files
        // too: those are symbolic links into Sources/YawnHelper, so there is only one copy to change.
        .target(name: "YawnCore"),                                   // rules and shared types, no side effects
        .target(name: "YawnAgents", dependencies: ["YawnCore"]),     // is Claude Code or Codex working?
        .executableTarget(name: "YawnHook"),                         // tiny command the agents' hooks run
        .target(name: "YawnPower", dependencies: ["YawnCore"]),      // keeps the Mac awake or lets it sleep
        .target(name: "YawnLink", dependencies: ["YawnCore"]),       // connection to the relay, pairing with the iPhone
        .target(name: "YawnMac", dependencies: ["YawnCore"]),        // lid, battery and heat
        .executableTarget(name: "YawnHelper"),                       // root helper, installed with the user's password
        .target(name: "YawnCrash"),                                  // tells a waiting shell when Yawn crashes
        .target(name: "YawnUI", dependencies: ["YawnCore"]),         // menu bar, setup and settings
        .executableTarget(name: "Yawn", dependencies: ["YawnCore", "YawnAgents", "YawnPower", "YawnUI", "YawnLink", "YawnMac", "YawnCrash"] + (updates ? ["Sparkle"] : []),
                          swiftSettings: updates ? [.define("UPDATES")] : []),
        .testTarget(name: "YawnCoreTests", dependencies: ["YawnCore"]),
        .testTarget(name: "YawnAgentsTests", dependencies: ["YawnAgents"]),
        .testTarget(name: "YawnPowerTests", dependencies: ["YawnPower"]),
        .testTarget(name: "YawnLinkTests", dependencies: ["YawnLink"]),
        .testTarget(name: "YawnMacTests", dependencies: ["YawnMac"]),
        .testTarget(name: "YawnUITests", dependencies: ["YawnUI"]),
        .testTarget(name: "YawnTests", dependencies: ["Yawn", "YawnLink", "YawnPower"]),
    ] + (updates ? [.binaryTarget(name: "Sparkle", path: ".build/sparkle/Sparkle.xcframework")] : [])
)
