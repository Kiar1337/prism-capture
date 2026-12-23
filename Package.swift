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
        .target(
            name: "PrismShaderTypes",
            path: "Sources/PrismShaderTypes",
            publicHeadersPath: "include"
        ),
        .executableTarget(
            name: "Prism",
            dependencies: ["PrismAtomics", "PrismShaderTypes"],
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
            dependencies: ["Prism", "PrismShaderTypes"],
            path: "Tests/PrismTests",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        )
    ]
)
