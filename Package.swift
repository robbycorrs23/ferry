// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "Ferry",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Ferry", targets: ["Ferry"]),
    ],
    targets: [
        .target(name: "FerryCore", path: "Sources/FerryCore"),
        .executableTarget(name: "Ferry", dependencies: ["FerryCore"], path: "Sources/Ferry"),
        .testTarget(name: "FerryCoreTests", dependencies: ["FerryCore"], path: "Tests/FerryCoreTests"),
    ]
)
