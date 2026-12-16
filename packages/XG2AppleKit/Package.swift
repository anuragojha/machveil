// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "XG2AppleKit",
    platforms: [
        .macOS(.v15),
        .iOS(.v18),
        .watchOS(.v11)
    ],
    products: [
        .library(
            name: "XG2AppleBridgeC",
            targets: ["XG2AppleBridgeC"]
        ),
        .library(
            name: "XG2AppleKit",
            targets: ["XG2AppleKit"]
        )
    ],
    dependencies: [
        .package(path: "../WristStickKit"),
        .package(path: "../DuoDeckKit")
    ],
    targets: [
        .target(
            name: "XG2AppleBridgeC",
            publicHeadersPath: "include"
        ),
        .target(
            name: "XG2AppleKit",
            dependencies: [
                "XG2AppleBridgeC",
                "WristStickKit",
                "DuoDeckKit"
            ]
        ),
        .testTarget(
            name: "XG2AppleKitTests",
            dependencies: [
                "XG2AppleKit",
                "WristStickKit",
                "DuoDeckKit"
            ]
        )
    ]
)
