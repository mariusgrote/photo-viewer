// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PhotoViewer",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "PhotoViewer", targets: ["PhotoViewer"])],
    targets: [
        .executableTarget(name: "PhotoViewer"),
        .testTarget(name: "PhotoViewerTests", dependencies: ["PhotoViewer"]),
        .testTarget(name: "PhotoViewerBenchmarks", dependencies: ["PhotoViewer"])
    ],
    swiftLanguageModes: [.v5]
)
