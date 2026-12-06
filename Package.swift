// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "VisorVM",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "VisorVMKit", targets: ["VisorVMKit"]),
        .executable(name: "visorvm", targets: ["visorvm"]),
        .executable(name: "VisorVMApp", targets: ["VisorVMApp"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.6.1"),
    ],
    targets: [
        .target(
            name: "VisorVMKit",
            resources: [.copy("Resources/windows-iso.sh"), .copy("Resources/hivex-setval.c")]
        ),
        .executableTarget(
            name: "visorvm",
            dependencies: [
                "VisorVMKit",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        .executableTarget(name: "VisorVMApp", dependencies: ["VisorVMKit"]),
        .testTarget(name: "VisorVMKitTests", dependencies: ["VisorVMKit"]),
    ]
)
