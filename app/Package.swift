// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Atelier",
    platforms: [.macOS(.v26)],
    targets: [
        .executableTarget(
            name: "Atelier",
            path: "Sources/Atelier",
            swiftSettings: [.swiftLanguageMode(.v6)]
        )
    ]
)
