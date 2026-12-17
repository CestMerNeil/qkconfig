// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "QK65Config",
    defaultLocalization: "zh-Hans",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "QK65Config", targets: ["QKConfigApp"])
    ],
    targets: [
        .target(name: "QKCore"),
        .executableTarget(name: "QKConfigApp", dependencies: ["QKCore"], resources: [.process("Resources")]),
        .testTarget(name: "QKConfigAppTests", dependencies: ["QKConfigApp", "QKCore"]),
        .testTarget(name: "QKCoreTests", dependencies: ["QKCore"])
    ]
)
