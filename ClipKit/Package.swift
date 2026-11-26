// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ClipKit",
    platforms: [.macOS("26.0")],
    products: [
        .library(name: "ClipCore", targets: ["ClipCore"]),
        .executable(name: "clipkit", targets: ["clipkit"]),
        .executable(name: "ClipKitApp", targets: ["ClipKitApp"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.5.0"),
        // FlowDown 作者的原生列表 / CoreText 文本库（MIT）：台本、弹幕这类跟着播放头滚的长列表
        .package(url: "https://github.com/Lakr233/ListViewKit", from: "4.7.0"),
        .package(url: "https://github.com/Lakr233/Litext", from: "3.6.5"),
    ],
    targets: [
        .target(name: "ClipCore", linkerSettings: [.linkedFramework("AVFoundation")]),
        .executableTarget(
            name: "clipkit",
            dependencies: [
                "ClipCore",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        .executableTarget(
            name: "ClipKitApp",
            dependencies: [
                "ClipCore",
                .product(name: "ListViewKit", package: "ListViewKit"),
                .product(name: "Litext", package: "Litext"),
            ],
            // SwiftPM 不会自动链接 AVKit；不显式链接，AVPlayerView 在运行时找不到类会直接崩溃
            linkerSettings: [.linkedFramework("AVKit"), .linkedFramework("AVFoundation")]
        ),
        .testTarget(name: "ClipCoreTests", dependencies: ["ClipCore"]),
    ]
)
