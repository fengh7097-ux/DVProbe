// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "DVProbeCore",
    platforms: [.macOS(.v13), .iOS(.v17)],
    products: [.library(name: "DVProbeCore", targets: ["DVProbeCore"])],
    targets: [
        .target(name: "DVProbeCore"),
        .testTarget(name: "DVProbeCoreTests", dependencies: ["DVProbeCore"])
    ]
)
