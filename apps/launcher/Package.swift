// swift-tools-version: 5.9
// SPDX-License-Identifier: 0BSD

import PackageDescription

let package = Package(
    name: "Metal360Launcher",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
    ],
    products: [
        .library(
            name: "Metal360LauncherCore",
            targets: ["Metal360LauncherCore"]
        ),
        .library(
            name: "Metal360BladesUI",
            targets: ["Metal360BladesUI"]
        ),
        .executable(
            name: "Metal360LauncherMac",
            targets: ["Metal360LauncherMac"]
        ),
    ],
    targets: [
        .target(
            name: "Metal360LauncherCore",
            path: "Sources/Metal360LauncherCore",
            resources: [.copy("Resources/content-catalog.json")]
        ),
        .target(
            name: "Metal360BladesUI",
            dependencies: ["Metal360LauncherCore"],
            path: "Sources/Metal360BladesUI"
        ),
        .executableTarget(
            name: "Metal360LauncherMac",
            dependencies: ["Metal360LauncherCore", "Metal360BladesUI"],
            path: "Sources/Metal360LauncherMac"
        ),
        .testTarget(
            name: "Metal360LauncherCoreTests",
            dependencies: ["Metal360LauncherCore", "Metal360BladesUI"],
            path: "Tests/Metal360LauncherCoreTests"
        ),
    ]
)
