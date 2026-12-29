// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AutoApprove",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "AutoApproveApp", targets: ["AutoApproveApp"]),
        .executable(name: "autoapprove", targets: ["AutoApproveCLI"]),
        .executable(name: "autoapprove-checks", targets: ["AutoApproveChecks"]),
        .library(name: "AutoApproveCore", targets: ["AutoApproveCore"])
    ],
    targets: [
        .systemLibrary(name: "CSQLite"),
        .target(name: "CPTY", exclude: ["vendor/libvterm/LICENSE", "vendor/libvterm/UPSTREAM.md"], cSettings: [.headerSearchPath("vendor/libvterm/include"), .headerSearchPath("vendor/libvterm/src")]),
        .target(name: "CTTYInput"),
        .target(name: "CLocalDashboard"),
        .target(name: "CNativePeer", linkerSettings: [.linkedLibrary("bsm")]),
        .target(name: "TerminalInputSupport", dependencies: ["CTTYInput"]),
        .target(name: "AutoApproveCore", dependencies: ["CSQLite", "CPTY", "CLocalDashboard", "CNativePeer", "TerminalInputSupport"], resources: [.copy("Resources/ChromeBridge"), .copy("Resources/ClaudePromptBridge"), .copy("Resources/RemoteWeb"), .copy("Resources/CloudflareRelay"), .copy("Resources/CodexOfficialRelease.json")]),
        .executableTarget(name: "AutoApproveApp", dependencies: ["AutoApproveCore"]),
        .executableTarget(name: "AutoApproveCLI", dependencies: ["AutoApproveCore"]),
        .executableTarget(name: "AutoApproveChecks", dependencies: ["AutoApproveCore"], path: "Tests/AutoApproveCoreTests", swiftSettings: [.unsafeFlags(["-parse-as-library"]), .unsafeFlags(["-Onone"], .when(configuration: .release))])
    ],
    swiftLanguageModes: [.v5]
)
