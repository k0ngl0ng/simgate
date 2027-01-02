// swift-tools-version:5.9
// Host-side unit tests for the pure call-audio / CallKit policy shared with
// the iOS app. `CallAudioPolicy.swift` is compiled both into the SIMGate app
// target (SIMGate.xcodeproj) and into this package, so the tests always run
// against the exact file the app ships.
//
//   cd ios && swift test
import PackageDescription

let package = Package(
    name: "SIMGatePolicy",
    platforms: [.macOS(.v12)],
    products: [
        .library(name: "SIMGatePolicy", targets: ["SIMGatePolicy"])
    ],
    targets: [
        .target(
            name: "SIMGatePolicy",
            path: "SIMGate",
            exclude: [
                "APIClient.swift",
                "AppModel.swift",
                "AudioFrame.swift",
                "CallAudio.swift",
                "CallKitBridge.swift",
                "LiveCommKitBridge.swift",
                "ContactsStore.swift",
                "Models.swift",
                "Ringer.swift",
                "SIMGateApp.swift",
                "Utilities.swift",
                "Views",
                "Assets.xcassets",
                "Info.plist"
            ],
            sources: ["CallAudioPolicy.swift"]
        ),
        .testTarget(
            name: "SIMGatePolicyTests",
            dependencies: ["SIMGatePolicy"],
            path: "Tests/SIMGatePolicyTests"
        )
    ]
)
