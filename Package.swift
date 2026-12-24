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
        .target(name: "YawnMac", dependencies: ["YawnCore"]),        // lid, screen, battery, heat and network
        .executableTarget(name: "YawnHelper"),                       // root helper, installed with the user's password
        .target(name: "YawnCrash"),                                  // tells a waiting shell when Yawn crashes
        .target(name: "YawnUI", dependencies: ["YawnCore"]),         // menu bar, setup and settings
        .executableTarget(name: "Yawn", dependencies: ["YawnCore", "YawnAgents", "YawnPower", "YawnUI", "YawnLink", "YawnMac", "YawnCrash"] + (updates ? ["Sparkle"] : []),
                          swiftSettings: updates ? [.define("UPDATES")] : []),
        .target(name: "TestHome", path: "tests/TestHome"),           // keeps the tests out of the real home folder
        .testTarget(name: "YawnCoreTests", dependencies: ["YawnCore", "TestHome"]),
        .testTarget(name: "YawnAgentsTests", dependencies: ["YawnAgents", "TestHome"]),
        .testTarget(name: "YawnPowerTests", dependencies: ["YawnPower", "TestHome"]),
        .testTarget(name: "YawnLinkTests", dependencies: ["YawnLink", "TestHome"]),
        .testTarget(name: "YawnMacTests", dependencies: ["YawnMac", "TestHome"]),
        .testTarget(name: "YawnUITests", dependencies: ["YawnUI", "TestHome"]),
        .testTarget(name: "YawnTests", dependencies: ["Yawn", "YawnLink", "YawnPower", "TestHome"]),
    ] + (updates ? [.binaryTarget(name: "Sparkle", path: ".build/sparkle/Sparkle.xcframework")] : [])
)
