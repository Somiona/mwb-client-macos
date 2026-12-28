// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MWBClient",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "MWBClient",
            path: "MWBClient",
            exclude: ["App/Info.plist", "App/MWBClient.entitlements", "Resources"]
        ),
        .testTarget(name: "MWBClientTests", dependencies: ["MWBClient"], path: "MWBClientTests"),
    ]
)
