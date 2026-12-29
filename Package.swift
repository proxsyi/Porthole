// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Porthole",
    platforms: [.macOS(.v15)],
    products: [.executable(name: "Porthole", targets: ["Porthole"])],
    targets: [.executableTarget(name: "Porthole"), .testTarget(name: "PortholeTests", dependencies: ["Porthole"])]
)
