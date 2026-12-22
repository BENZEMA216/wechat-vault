// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "WeChatVault",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "WeChatForAgentCore", targets: ["WeChatForAgentCore"]),
        .library(name: "WeChatVaultCore", targets: ["WeChatVaultCore"]),
        .library(name: "WeChatCaptureEngine", targets: ["WeChatCaptureEngine"]),
        .executable(name: "WeChatVault", targets: ["WeChatVaultApp"]),
        .executable(name: "wechat-vault-cli", targets: ["WeChatVaultCLI"])
    ],
    targets: [
        .target(
            name: "WeChatShareKit",
            path: "Sources/WeChatShareKit"
        ),
        .target(
            name: "WeChatForAgentCore",
            path: "Sources/WeChatForAgentCore",
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedLibrary("z")
            ]
        ),
        .target(
            name: "WeChatVaultCore",
            dependencies: ["WeChatForAgentCore"],
            path: "Sources/WeChatVaultCore"
        ),
        .target(
            name: "WeChatCaptureEngine",
            dependencies: ["WeChatForAgentCore", "WeChatVaultCore", "WeChatShareKit"],
            path: "Sources/WeChatCaptureEngine",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("IOKit"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("Vision")
            ]
        ),
        .executableTarget(
            name: "WeChatVaultApp",
            dependencies: ["WeChatForAgentCore", "WeChatVaultCore", "WeChatCaptureEngine"],
            path: "Sources/WeChatVaultApp",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("UniformTypeIdentifiers")
            ]
        ),
        .executableTarget(
            name: "WeChatVaultCLI",
            dependencies: ["WeChatForAgentCore", "WeChatVaultCore"],
            path: "Sources/WeChatVaultCLI"
        ),
        .executableTarget(
            name: "wechat-vault-tests",
            dependencies: ["WeChatForAgentCore", "WeChatVaultCore", "WeChatCaptureEngine"],
            path: "Tests/WeChatVaultTestRunner"
        ),
        .testTarget(
            name: "WeChatVaultTests",
            dependencies: ["WeChatForAgentCore", "WeChatVaultCore", "WeChatCaptureEngine"],
            path: "Tests/WeChatVaultTests"
        )
    ]
)
