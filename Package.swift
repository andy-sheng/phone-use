// swift-tools-version: 6.0
import Foundation
import PackageDescription

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path

func infoPlist(_ name: String) -> [LinkerSetting] {
    [.unsafeFlags([
        "-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist",
        "-Xlinker", "\(root)/Support/\(name)",
    ])]
}

// SwiftPM records the deployment target as the SDK version, and AppKit keeps apps linked against
// an SDK older than 26 in the pre-Liquid Glass appearance (no floating sidebar, no glass).
let modernAppearance: [LinkerSetting] = [
    .unsafeFlags(["-Xlinker", "-platform_version", "-Xlinker", "macos", "-Xlinker", "15.0", "-Xlinker", "26.0"]),
]

let package = Package(
    name: "phone-use",
    defaultLocalization: "en",
    platforms: [.macOS(.v15), .iOS(.v18)],
    products: [
        .library(name: "PhoneUseRemote", targets: ["PhoneUseRemote"]),
        .library(name: "PhoneUseKit", targets: ["PhoneUseKit"]),
        .library(name: "PhoneUseUI", targets: ["PhoneUseUI"]),
        .library(name: "PhoneUseMCP", targets: ["PhoneUseMCP"]),
        .library(name: "AppUpdates", targets: ["AppUpdates"]),
        .executable(name: "phone-use", targets: ["PhoneUseCLI"]),
        .executable(name: "phone-use-mcp", targets: ["PhoneUseMCPServer"]),
        .executable(name: "phone-use-app", targets: ["PhoneUseApp"]),
    ],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1"),
    ],
    targets: [
        // Framework. PhoneUseRemote is the network protocol shared with the iPhone client and
        // builds for iOS; everything else is macOS only.
        .target(name: "PhoneUseRemote", resources: [.process("Resources")]),
        .target(name: "PhoneUseKit", dependencies: ["PhoneUseRemote"], resources: [.process("Resources")]),
        .target(name: "PhoneUseUI", dependencies: ["PhoneUseKit", "PhoneUseRemote"], resources: [.process("Resources")]),

        // Shared application update support, outside the device framework.
        .target(name: "AppUpdates", dependencies: [.product(name: "Sparkle", package: "Sparkle")]),

        // phone-use
        .target(name: "PhoneUseMCP", dependencies: ["PhoneUseKit"]),
        .executableTarget(name: "PhoneUseCLI", dependencies: ["PhoneUseKit"],
                          linkerSettings: infoPlist("PhoneUseCLI-Info.plist")),
        .executableTarget(name: "PhoneUseMCPServer", dependencies: ["PhoneUseKit", "PhoneUseMCP"]),
        .executableTarget(
            name: "PhoneUseApp",
            dependencies: ["PhoneUseKit", "PhoneUseRemote", "PhoneUseUI", "PhoneUseMCP", "AppUpdates"],
            resources: [.process("Resources")],
            // A bare SwiftPM executable has no bundle, so the camera usage string USB capture
            // needs is embedded straight into the binary. Packaged builds get a real Info.plist.
            linkerSettings: infoPlist("PhoneUseApp-Info.plist") + modernAppearance
        ),

        .testTarget(name: "PhoneUseRemoteTests", dependencies: ["PhoneUseRemote"]),
        .testTarget(name: "PhoneUseKitTests", dependencies: ["PhoneUseKit", "PhoneUseRemote"]),
        .testTarget(name: "PhoneUseCLITests", dependencies: ["PhoneUseCLI"]),
        .testTarget(name: "PhoneUseUITests", dependencies: ["PhoneUseUI", "PhoneUseKit"]),
        .testTarget(name: "PhoneUseMCPTests", dependencies: ["PhoneUseMCP", "PhoneUseKit"]),
        .testTarget(name: "PhoneUseAppTests", dependencies: ["PhoneUseApp", "PhoneUseKit"]),
        .testTarget(name: "AppUpdatesTests", dependencies: ["AppUpdates"]),
    ],
    swiftLanguageModes: [.v5]
)
