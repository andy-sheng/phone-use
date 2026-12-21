// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "interop",
    platforms: [.macOS(.v15)],
    targets: [
        .target(name: "PhoneUseRemote"),
        .executableTarget(name: "interop", dependencies: ["PhoneUseRemote"]),
    ],
    swiftLanguageModes: [.v5]
)
