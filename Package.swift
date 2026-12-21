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
        .target(
            name: "PrismAtomics",
            path: "Sources/PrismAtomics",
            publicHeadersPath: "include"
        ),
        .executableTarget(
            name: "Prism",
            dependencies: ["PrismAtomics"],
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
