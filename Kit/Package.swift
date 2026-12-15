// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "DiskCleanerKit",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "DiskCleanerKit", targets: ["DiskCleanerKit"]),
    ],
    targets: [
        .target(name: "DiskCleanerKit"),
        .executableTarget(name: "dcscan", dependencies: ["DiskCleanerKit"]),
        .testTarget(name: "DiskCleanerKitTests", dependencies: ["DiskCleanerKit"]),
    ]
)
