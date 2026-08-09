// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "MyTaskbar",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "MyTaskbar",
            path: "Sources/MyTaskbar"
        ),
        .testTarget(
            name: "TaskbarTests",
            dependencies: ["MyTaskbar"],
            path: "Tests/TaskbarTests"
        )
    ]
)
