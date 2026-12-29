// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Porthole",
    platforms: [.macOS(.v15)],
    products: [.executable(name: "Porthole", targets: ["Porthole"])],
    dependencies: [.package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.11.1")],
    targets: [
        .executableTarget(
            name: "Porthole",
            dependencies: [.product(name: "Sparkle", package: "Sparkle")],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
        ),
        .testTarget(name: "PortholeTests", dependencies: ["Porthole"])
    ]
)
