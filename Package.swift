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
        // ObjC @try/@catch 桥接：Swift 的 scheduleBuffer 不 throws，
        // 底层抛的是 NSException，只能靠 Objective-C 捕获后转成 NSError。
        .target(
            name: "AfterglowAudioBridge",
            path: "Sources/AfterglowAudioBridge",
            publicHeadersPath: "include",
            linkerSettings: [.linkedFramework("AVFoundation", .when(platforms: [.macOS]))]
        ),
        .target(
            name: "AfterglowKit",
            dependencies: ["AfterglowAudioBridge"],
            path: "Sources/AfterglowKit"
        ),
        .executableTarget(
            name: "Afterglow",
            dependencies: ["AfterglowKit"],
            path: "Sources/Afterglow"
        ),
        .testTarget(
            name: "AfterglowKitTests",
            dependencies: ["AfterglowKit", "AfterglowAudioBridge"],
            path: "Tests/AfterglowKitTests"
        ),
    ]
)
