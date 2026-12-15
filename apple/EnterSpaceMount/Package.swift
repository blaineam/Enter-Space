// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "EnterSpaceMount",
    platforms: [.macOS(.v13)],
    targets: [
        // Pure helpers (frame crypto, name sanitizers) — unit tested.
        .target(
            name: "MountHelperCore",
            path: "Sources/MountHelperCore"
        ),
        .executableTarget(
            name: "EnterSpaceMount",
            dependencies: ["MountHelperCore"],
            path: "Sources/EnterSpaceMount",
            linkerSettings: [
                .linkedFramework("NetFS"),
                .linkedFramework("Security"),
            ]
        ),
        .testTarget(
            name: "MountHelperCoreTests",
            dependencies: ["MountHelperCore"],
            path: "Tests/MountHelperCoreTests"
        ),
    ]
)
