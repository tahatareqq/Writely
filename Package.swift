// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Writely",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "Writely",
            path: "Sources/Writely",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Network"),
                .linkedFramework("ServiceManagement")
            ]
        )
    ]
)
