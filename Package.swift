// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Automation",
    platforms: [.macOS(.v14), .iOS("26.0")],
    products: [
        .library(name: "AutomationMobileCore", targets: ["AutomationMobileCore"]),
    ],
    targets: [
        .executableTarget(name: "Automation"),
        .testTarget(name: "AutomationTests", dependencies: ["Automation"]),
        .target(name: "AutomationMobileCore"),
        .testTarget(name: "AutomationMobileCoreTests", dependencies: ["AutomationMobileCore"]),
    ]
)
