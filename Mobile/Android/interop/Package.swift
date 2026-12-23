// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "interop",
    platforms: [.macOS(.v15)],
    targets: [
        // Without its translations the server's messages are in English.
        .target(name: "PhoneUseRemote", exclude: ["Resources"]),
        .executableTarget(name: "interop", dependencies: ["PhoneUseRemote"]),
    ],
    swiftLanguageModes: [.v5]
)
