// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "MultiASRApp",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "MultiASRApp", targets: ["MultiASRApp"]),
    ],
    targets: [
        .executableTarget(name: "MultiASRApp"),
        .testTarget(name: "MultiASRAppTests", dependencies: ["MultiASRApp"]),
    ]
)
