// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Tab",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "Tab", targets: ["TabApp"])
    ],
    targets: [
        .target(
            name: "CSkyLight",
            path: "Sources/CSkyLight",
            publicHeadersPath: "include",
            linkerSettings: [
                .linkedFramework("ApplicationServices"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreFoundation")
            ]
        ),
        .executableTarget(
            name: "TabApp",
            dependencies: ["CSkyLight"],
            path: "Sources/TabApp",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Carbon"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("ServiceManagement")
            ]
        )
    ]
)
