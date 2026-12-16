// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "WristStickKit",
    platforms: [
        .macOS(.v15),
        .iOS(.v18),
        .watchOS(.v11)
    ],
    products: [
        .library(
            name: "WristStickKit",
            targets: ["WristStickKit"]
        )
    ],
    targets: [
        .target(
            name: "WristStickKit"
        ),
        .testTarget(
            name: "WristStickKitTests",
            dependencies: ["WristStickKit"]
        )
    ]
)
