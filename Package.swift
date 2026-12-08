// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Jimaku",
    platforms: [.macOS("15.0")],
    products: [.executable(name: "jimaku", targets: ["JimakuApp"])],
    targets: [
        .target(name: "JimakuCore"),
        .executableTarget(name: "JimakuApp", dependencies: ["JimakuCore"]),
        .testTarget(name: "JimakuCoreTests", dependencies: ["JimakuCore"]),
        .testTarget(name: "JimakuAppTests", dependencies: ["JimakuApp"]),
    ]
)
