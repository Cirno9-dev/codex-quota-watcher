// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "CodexQuotaWatcher",
    platforms: [.macOS(.v13)],
    dependencies: [
        .package(url: "https://github.com/apple/swift-nio.git", exact: "2.83.0")
    ],
    targets: [
        .executableTarget(name: "CodexQuotaWatcher", dependencies: [
            .product(name: "NIOCore", package: "swift-nio"),
            .product(name: "NIOPosix", package: "swift-nio"),
            .product(name: "NIOHTTP1", package: "swift-nio"),
            .product(name: "NIOWebSocket", package: "swift-nio")
        ]),
        .testTarget(name: "CodexQuotaWatcherTests", dependencies: ["CodexQuotaWatcher"])
    ]
)
