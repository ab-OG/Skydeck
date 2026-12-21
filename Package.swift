// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Skydeck",
    platforms: [
        .macOS(.v26)
    ],
    products: [
        .executable(name: "Skydeck", targets: ["Skydeck"])
    ],
    targets: [
        .executableTarget(
            name: "Skydeck",
            path: "Sources/Skydeck",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .testTarget(
            name: "SkydeckTests",
            dependencies: ["Skydeck"],
            path: "Tests/SkydeckTests",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        )
    ]
)
