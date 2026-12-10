// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Afterglow",
    platforms: [.macOS(.v12)],
    products: [
        .executable(name: "Afterglow", targets: ["Afterglow"]),
        .library(name: "AfterglowKit", targets: ["AfterglowKit"]),
    ],
    targets: [
        .target(name: "AfterglowKit", path: "Sources/AfterglowKit"),
        .executableTarget(
            name: "Afterglow",
            dependencies: ["AfterglowKit"],
            path: "Sources/Afterglow"
        ),
        .testTarget(
            name: "AfterglowKitTests",
            dependencies: ["AfterglowKit"],
            path: "Tests/AfterglowKitTests"
        ),
    ]
)
