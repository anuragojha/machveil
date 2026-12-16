// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DuoDeckKit",
    platforms: [
        .macOS(.v15),
        .iOS(.v18),
        .watchOS(.v11)
    ],
    products: [
        .library(
            name: "DuoDeckKit",
            targets: ["DuoDeckKit"]
        )
    ],
    targets: [
        .target(
            name: "DuoDeckKit"
        ),
        .testTarget(
            name: "DuoDeckKitTests",
            dependencies: ["DuoDeckKit"]
        )
    ]
)
