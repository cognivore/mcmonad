// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "mcmonad-core",
    platforms: [.macOS(.v14)],
    targets: [
        // Obj-C @try/@catch shim. AVFoundation/AppKit still signal some
        // failures by raising NSException, which Swift cannot catch and which
        // corrupts the concurrency runtime if it unwinds through Swift frames.
        .target(
            name: "MCObjCGuard",
            path: "Sources/MCObjCGuard"
        ),
        // What mcmonad-core and its link helper say to each other.
        .target(name: "MCLinkWire", path: "Sources/MCLinkWire",
                swiftSettings: [.swiftLanguageMode(.v6)]),
        // The default browser while `linkBrowser` is set; the app bundle puts
        // it in MCMonadCore.app/Contents/Helpers/MCMonadLinks.app.
        .executableTarget(name: "mcmonad-links", dependencies: ["MCLinkWire"],
                          path: "Sources/MCMonadLinks",
                          swiftSettings: [.swiftLanguageMode(.v6)]),
        .executableTarget(
            name: "mcmonad-core",
            dependencies: ["MCObjCGuard", "MCLinkWire"],
            path: "Sources/MCMonadCore",
            swiftSettings: [.swiftLanguageMode(.v6)],
            linkerSettings: [
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Carbon"),
                .linkedFramework("Speech"),
                .linkedFramework("AVFoundation"),
                // Embed an Info.plist into the bare binary's __TEXT,__info_plist
                // section. mcmonad-core is exec'd directly by the launcher (not
                // via `open MCMonad.app`), so macOS does NOT associate it with
                // the bundle's Info.plist — without this the daemon carries no
                // NSMicrophoneUsageDescription / NSSpeechRecognitionUsageDescription
                // and TCC denies mic/speech without ever prompting. Path is
                // relative to the package root (the swift-build CWD).
                .unsafeFlags([
                    "-F/System/Library/PrivateFrameworks", "-framework", "SkyLight",
                    "-Xlinker", "-sectcreate",
                    "-Xlinker", "__TEXT",
                    "-Xlinker", "__info_plist",
                    "-Xlinker", "Sources/MCMonadCore/Resources/Info.plist",
                ])
            ]
        )
    ]
)
