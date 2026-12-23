// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Sonoris",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "Sonoris", targets: ["Sonoris"]),
        .library(name: "SonorisCore", targets: ["SonorisCore"])
    ],
    dependencies: [
        .package(url: "https://github.com/swhitty/FlyingFox", from: "0.27.0")
    ],
    targets: [
        .target(
            name: "SonorisCore",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "Sonoris",
            dependencies: [
                "SonorisCore",
                .product(name: "FlyingFox", package: "FlyingFox"),
                .product(name: "FlyingSocks", package: "FlyingFox")
            ],
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [
                .linkedFramework("iTunesLibrary")
            ]
        ),
        .testTarget(
            name: "SonorisTests",
            dependencies: ["SonorisCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
