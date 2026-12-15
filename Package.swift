// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "OpenDive",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "OpenDiveCore", targets: ["OpenDiveCore"]),
        .executable(name: "OpenDive", targets: ["OpenDiveApp"]),
        .executable(name: "opendive-cli", targets: ["OpenDiveCLI"])
    ],
    targets: [
        .target(
            name: "OpenDiveCore",
            path: "Sources/OpenDiveCore",
            linkerSettings: [
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Speech"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreImage"),
                .linkedFramework("AppKit"),
                .linkedFramework("Security")
            ]
        ),
        .executableTarget(
            name: "OpenDiveApp",
            dependencies: ["OpenDiveCore"],
            path: "Sources/OpenDiveApp",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("Carbon")
            ]
        ),
        .executableTarget(
            name: "OpenDiveCLI",
            dependencies: ["OpenDiveCore"],
            path: "Sources/OpenDiveCLI"
        ),
        .testTarget(
            name: "OpenDiveCoreTests",
            dependencies: ["OpenDiveCore"],
            path: "Tests/OpenDiveCoreTests"
        )
    ]
)
