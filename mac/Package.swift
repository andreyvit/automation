// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Automation",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "Automation"),
        .testTarget(name: "AutomationTests", dependencies: ["Automation"]),
    ]
)
