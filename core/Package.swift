// swift-tools-version: 6.0
import Foundation
import PackageDescription

let windowServer: [Target] = [
    .target(name: "MCLog"),
    .target(name: "MCLocalSocket"),
    .target(name: "MCWindowModel"),
    .target(
        name: "MCWindowServer",
        dependencies: ["MCWindowModel", "MCLog", "MCLocalSocket"],
        path: "Sources/MCMonadCore",
        exclude: ["Resources"],
        linkerSettings: [
            .linkedFramework("ApplicationServices"),
            .linkedFramework("Carbon"),
            .unsafeFlags(["-F/System/Library/PrivateFrameworks", "-framework", "SkyLight"]),
        ]
    ),
    .executableTarget(name: "mcmonad-minimal", dependencies: ["MCWindowServer"], path: "Sources/MCMinimal"),
    .testTarget(name: "ServerChecks", dependencies: ["MCWindowModel", "MCWindowServer", "MCLocalSocket"], path: "Tests/Server"),
]

func contrib(_ name: String, _ dependencies: [Target.Dependency] = []) -> Target {
    .target(name: "MC" + name, dependencies: dependencies, path: "Contrib/\(name.lowercased())/swift")
}

let desktop: [Target] = [
    .target(name: "MCProcess"),
    .testTarget(name: "ProcessChecks", dependencies: ["MCProcess"], path: "Tests/Process"),
    .target(name: "MCObjCGuard", path: "Contrib/voice/guard"),
    .target(name: "MCLinkWire", path: "Contrib/links/wire"),
    contrib("Search"),
    contrib("Notice"),
    contrib("Capture", ["MCSearch", "MCWindowModel"]),
    contrib("Index", ["MCWindowModel", "MCCapture", "MCSearch"]),
    contrib("Later", ["MCProcess", "MCWindowModel", "MCCapture", "MCNotice"]),
    contrib("Ask", ["MCProcess", "MCWindowModel", "MCSearch", "MCLog"]),
    contrib("Awake", ["MCProcess"]),
    contrib("Voice", ["MCObjCGuard"]),
    contrib("Timer", ["MCWindowModel", "MCNotice"]),
    contrib("Overlay", ["MCWindowModel", "MCLog", "MCNotice"]),
    contrib("Links", ["MCLinkWire", "MCWindowModel", "MCWindowServer", "MCNotice", "MCLog"]),
    contrib("Query", ["MCLinkWire", "MCWindowModel", "MCLocalSocket"]),
    contrib("Menu", ["MCWindowModel", "MCAsk", "MCAwake", "MCNotice"]),
    contrib("Launcher", [
        "MCWindowModel", "MCWindowServer", "MCLog", "MCNotice", "MCSearch",
        "MCVoice", "MCIndex", "MCAsk", "MCLater", "MCAwake",
    ]),
    .executableTarget(name: "mcmonad-links", dependencies: ["MCLinkWire", "MCLocalSocket"], path: "Contrib/links/helper"),
    .executableTarget(
        name: "mcmonad-core",
        dependencies: [
            "MCWindowServer", "MCWindowModel", "MCLog", "MCOverlay", "MCMenu", "MCQuery",
            "MCLinks", "MCTimer", "MCAwake", "MCAsk", "MCIndex", "MCLauncher",
        ],
        path: "Sources/MCDesktop",
        linkerSettings: [
            .linkedFramework("Speech"),
            .linkedFramework("AVFoundation"),
            // A direct launch needs the microphone and speech usage descriptions
            // in the executable itself for TCC to offer the permission prompts.
            .unsafeFlags([
                "-Xlinker", "-sectcreate",
                "-Xlinker", "__TEXT",
                "-Xlinker", "__info_plist",
                "-Xlinker", "Sources/MCMonadCore/Resources/Info.plist",
            ]),
        ]
    ),
    checks("Ask", ["MCWindowModel"]),
    checks("Awake"),
    checks("Capture", ["MCIndex", "MCWindowModel"]),
    checks("Index", ["MCCapture", "MCSearch", "MCWindowModel"]),
    checks("Later", ["MCCapture", "MCWindowModel"]),
    checks("Launcher", ["MCWindowModel", "MCAsk", "MCLater", "MCNotice", "MCIndex"]),
    checks("Links", ["MCLinkWire"]),
    checks("Menu", ["MCWindowModel", "MCAsk", "MCAwake"]),
    checks("Query", ["MCWindowModel", "MCLocalSocket"]),
    checks("Search"),
    checks("Timer", ["MCWindowModel"]),
    checks("Voice"),
]

func checks(_ name: String, _ dependencies: [Target.Dependency] = []) -> Target {
    .testTarget(
        name: name + "Checks",
        dependencies: [.target(name: "MC" + name)] + dependencies,
        path: "Contrib/\(name.lowercased())/checks"
    )
}

// An independently vendored build can omit the whole Contrib directory.
let hasDesktop = FileManager.default.fileExists(atPath: Context.packageDirectory + "/Contrib")
let package = Package(
    name: "mcmonad-core",
    platforms: [.macOS(.v14)],
    targets: windowServer + (hasDesktop ? desktop : [])
)
