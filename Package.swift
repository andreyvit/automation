// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Automation",
    platforms: [.macOS(.v14), .iOS("26.0")],
    products: [
        .library(name: "AutomationMobileCore", targets: ["AutomationMobileCore"]),
    ],
    targets: [
        .target(name: "AutomationShared"),
        .testTarget(name: "AutomationSharedTests", dependencies: ["AutomationShared"]),
        .executableTarget(name: "Automation", dependencies: ["AutomationShared"]),
        .testTarget(name: "AutomationTests", dependencies: ["Automation"]),
        .target(name: "CFvad", path: "Vendor/CFvad", sources: ["src"], publicHeadersPath: "include"),
        .target(name: "AutomationMobileCore", dependencies: ["AutomationShared", "CFvad"]),
        .testTarget(name: "AutomationMobileCoreTests", dependencies: ["AutomationMobileCore"]),
    ]
)
