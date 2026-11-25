// swift-tools-version: 6.0
// Native repository review app and its Git integration tests.
import PackageDescription

let package = Package(
    name: "Debrief",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "Debrief", targets: ["Debrief"]),
               .executable(name: "debrief-cli", targets: ["DebriefCLI"])],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle.git", exact: "2.10.1")
    ],
    targets: [
        .target(name: "DebriefControl"),
        .executableTarget(name: "DebriefCLI", dependencies: ["DebriefControl"]),
        .executableTarget(
            name: "Debrief",
            dependencies: ["DebriefControl", .product(name: "Sparkle", package: "Sparkle")],
            resources: [.copy("Resources")]
        ),
        .testTarget(name: "DebriefTests", dependencies: ["Debrief", "DebriefControl"])
    ]
)
