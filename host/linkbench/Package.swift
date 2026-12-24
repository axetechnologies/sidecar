// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "linkbench",
    platforms: [.macOS(.v13)],
    targets: [.executableTarget(name: "linkbench", path: "Sources/linkbench")]
)
