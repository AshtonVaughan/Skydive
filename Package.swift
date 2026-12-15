// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ProjectMach",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "MachShared", targets: ["MachShared"]),
        .library(name: "MachCore", targets: ["MachCore"]),
        .executable(name: "mach-agent", targets: ["MachAgent"]),
        .executable(name: "mach-bench", targets: ["MachBench"])
    ],
    targets: [
        .target(
            name: "MachShared",
            path: "Sources/MachShared",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "MachCore",
            dependencies: ["MachShared"],
            path: "Sources/MachCore",
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("Metal"),
                .linkedFramework("MetalPerformanceShaders"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("IOSurface"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Vision"),
                .linkedFramework("Accelerate"),
                .linkedFramework("AppKit"),
                .linkedFramework("Security"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Speech")
            ]
        ),
        .executableTarget(
            name: "MachAgent",
            dependencies: ["MachShared", "MachCore"],
            path: "Sources/MachAgent",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "MachBench",
            dependencies: ["MachShared"],
            path: "Sources/MachBench",
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("Metal"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("Vision"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Speech"),
                .linkedFramework("PDFKit")
            ]
        )
    ]
)
