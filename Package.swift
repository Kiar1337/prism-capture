// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Prism",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "Prism", targets: ["Prism"])
    ],
    targets: [
        .executableTarget(
            name: "Prism",
            path: "Sources/Prism",
            resources: [
                .copy("Rendering/Shaders.metal")
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .testTarget(
            name: "PrismTests",
            dependencies: ["Prism"],
            path: "Tests/PrismTests",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        )
    ]
)
