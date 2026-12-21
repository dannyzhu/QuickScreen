// swift-tools-version: 6.0
import Foundation
import PackageDescription

let packageDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
let coreIncludeDir = "\(packageDir)/../core/include"
let coreReleaseLibDir = "\(packageDir)/../core/target/release"

let package = Package(
    name: "QuickScreen",
    platforms: [
        .macOS("14.2")
    ],
    products: [
        .library(name: "QuickScreenKit", targets: ["QuickScreenKit"]),
        .library(name: "QuickScreenSystem", targets: ["QuickScreenSystem"]),
        .library(name: "CoreBridge", targets: ["CoreBridge"]),
        .executable(name: "QuickScreenApp", targets: ["QuickScreenApp"])
    ],
    targets: [
        .target(
            name: "QuickScreenKit",
            path: "Sources/QuickScreenKit"
        ),
        .target(
            name: "QuickScreenSystem",
            dependencies: ["QuickScreenKit", "CoreBridge"],
            path: "Sources/QuickScreenSystem",
            resources: [.process("StandbyAssets")]
        ),
        .target(
            name: "CQuickScreenCore",
            path: "Sources/CQuickScreenCore",
            publicHeadersPath: "include",
            cSettings: [
                .unsafeFlags(["-I\(coreIncludeDir)"])
            ]
        ),
        .target(
            name: "CoreBridge",
            dependencies: ["QuickScreenKit", "CQuickScreenCore"],
            path: "Sources/CoreBridge",
            cSettings: [
                .unsafeFlags(["-I\(coreIncludeDir)"])
            ],
            linkerSettings: [
                .unsafeFlags(["\(coreReleaseLibDir)/libquickscreen_core.a", "-liconv"]),
                .linkedFramework("Security"),
                .linkedFramework("SystemConfiguration")
            ]
        ),
        .executableTarget(
            name: "QuickScreenApp",
            dependencies: ["QuickScreenKit", "QuickScreenSystem", "CoreBridge"],
            path: "Sources/QuickScreenApp"
        ),
        .testTarget(
            name: "QuickScreenAppTests",
            dependencies: ["QuickScreenApp"],
            path: "Tests/QuickScreenAppTests"
        ),
        .testTarget(
            name: "QuickScreenKitTests",
            dependencies: ["QuickScreenKit"],
            path: "Tests/QuickScreenKitTests"
        ),
        .testTarget(
            name: "QuickScreenSystemTests",
            dependencies: ["QuickScreenSystem", "QuickScreenKit"],
            path: "Tests/QuickScreenSystemTests"
        ),
        .testTarget(
            name: "CoreBridgeTests",
            dependencies: ["CoreBridge", "QuickScreenKit", "QuickScreenSystem"],
            path: "Tests/CoreBridgeTests"
        )
    ]
)
