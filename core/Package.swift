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

// Each suite depends on its own library. An empty checks list adds no
// other dependencies. A nil list means this library has no suite.
func contrib(_ name: String, _ dependencies: [Target.Dependency] = [], checks: [Target.Dependency]?) -> [Target] {
    let path = "Contrib/\(name.lowercased())"
    let library = Target.target(name: "MC" + name, dependencies: dependencies, path: path + "/swift")
    guard let checks else { return [library] }
    return [library, .testTarget(
        name: name + "Checks",
        dependencies: [.target(name: library.name)] + checks,
        path: path + "/checks"
    )]
}

let featureTargets = [
    contrib("Search", checks: []),
    contrib("Notice", checks: nil),
    contrib("Capture", ["MCSearch", "MCWindowModel"], checks: ["MCIndex", "MCWindowModel"]),
    contrib("Index", ["MCWindowModel", "MCCapture", "MCSearch"],
            checks: ["MCCapture", "MCSearch", "MCWindowModel"]),
    contrib("Later", ["MCProcess", "MCWindowModel", "MCCapture", "MCNotice"],
            checks: ["MCCapture", "MCWindowModel"]),
    contrib("Ask", ["MCProcess", "MCWindowModel", "MCSearch", "MCLog"], checks: ["MCWindowModel"]),
    contrib("Awake", ["MCProcess"], checks: []),
    contrib("Voice", ["MCObjCGuard"], checks: []),
    contrib("Timer", ["MCWindowModel", "MCNotice"], checks: ["MCWindowModel"]),
    contrib("Overlay", ["MCWindowModel", "MCLog", "MCNotice"], checks: nil),
    contrib("Links", ["MCLinkWire", "MCWindowModel", "MCWindowServer", "MCNotice", "MCLog"],
            checks: ["MCLinkWire"]),
    contrib("Query", ["MCLinkWire", "MCWindowModel", "MCLocalSocket"],
            checks: ["MCWindowModel", "MCLocalSocket"]),
    contrib("Menu", ["MCWindowModel", "MCAsk", "MCAwake", "MCNotice"],
            checks: ["MCWindowModel", "MCAsk", "MCAwake"]),
    contrib("Launcher", [
        "MCWindowModel", "MCWindowServer", "MCLog", "MCNotice", "MCSearch",
        "MCVoice", "MCIndex", "MCAsk", "MCLater", "MCAwake",
    ], checks: ["MCWindowModel", "MCAsk", "MCLater", "MCNotice", "MCIndex"]),
].joined()

let desktop: [Target] = [
    .target(name: "MCProcess"),
    .testTarget(name: "ProcessChecks", dependencies: ["MCProcess"], path: "Tests/Process"),
    .target(name: "MCObjCGuard", path: "Contrib/voice/guard"),
    .target(name: "MCLinkWire", path: "Contrib/links/wire"),
] + featureTargets + [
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
]

// An independently vendored build can omit the whole Contrib directory.
let hasDesktop = FileManager.default.fileExists(atPath: Context.packageDirectory + "/Contrib")
let package = Package(
    name: "mcmonad-core",
    platforms: [.macOS(.v14)],
    targets: windowServer + (hasDesktop ? desktop : [])
)
