// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Dolmetscher",
    platforms: [
        .macOS("14.2")
    ],
    products: [
        .library(name: "DolmetscherCore", targets: ["DolmetscherCore"]),
        .executable(name: "Dolmetscher", targets: ["Dolmetscher"])
    ],
    targets: [
        .target(
            name: "DolmetscherCore",
            path: "Sources/DolmetscherCore",
            linkerSettings: [
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("Security")
            ]
        ),
        // Lightweight test harness so `swift test` works with the Command Line Tools
        // toolchain, which ships Swift Testing but no discoverable XCTest framework.
        .target(
            name: "Testing",
            path: "Sources/Testing"
        ),
        .executableTarget(
            name: "Dolmetscher",
            dependencies: ["DolmetscherCore"],
            path: "Sources/Dolmetscher",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("Carbon")
            ]
        ),
        .testTarget(
            name: "DolmetscherCoreTests",
            dependencies: ["DolmetscherCore", "Testing"],
            path: "Tests/DolmetscherCoreTests",
            resources: [
                .copy("Fixtures")
            ]
        )
    ]
)
