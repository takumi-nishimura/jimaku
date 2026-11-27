// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Jimaku",
    platforms: [.macOS("15.0")],
    products: [.executable(name: "jimaku", targets: ["STTApp"])],
    targets: [
        .target(name: "STTCore"),
        .executableTarget(name: "STTApp", dependencies: ["STTCore"]),
        .testTarget(name: "STTCoreTests", dependencies: ["STTCore"]),
    ]
)
