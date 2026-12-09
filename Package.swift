// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "Headroom",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "HeadroomCore"),
        .executableTarget(name: "headroom", dependencies: ["HeadroomCore"]),
        .executableTarget(
            name: "HeadroomBar",
            dependencies: ["HeadroomCore"],
            resources: [.copy("Resources/Fonts")]
        ),
    ]
)
