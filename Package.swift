// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "slim-browser",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "SlimCore", targets: ["SlimCore"]),
        .executable(name: "slimd", targets: ["slimd"]),
        .executable(name: "slim", targets: ["slim"]),
    ],
    targets: [
        .target(
            name: "SlimCore",
            path: "Sources/SlimCore",
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedFramework("AppKit"),
                .linkedFramework("WebKit"),
                .linkedFramework("Network"),
                .linkedFramework("ImageIO"),
                .linkedFramework("Accelerate"),
                .linkedLibrary("compression"),
                .linkedFramework("UserNotifications"),
            ]
        ),
        .executableTarget(
            name: "slimd",
            dependencies: ["SlimCore"],
            path: "Sources/slimd"
        ),
        .executableTarget(
            name: "slim",
            dependencies: ["SlimCore"],
            path: "Sources/slim"
        ),
        .testTarget(
            name: "SlimCoreTests",
            dependencies: ["SlimCore"],
            path: "Tests/SlimCoreTests"
        ),
    ]
)
