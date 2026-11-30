// swift-tools-version: 5.10
// Macap: single-file app; frame interpolation comes from macOS 26 (VideoToolbox).
import PackageDescription
let package = Package(
    name: "Macap",
    platforms: [.macOS("26.0")],
    targets: [.executableTarget(name: "Macap",
                                path: ".", exclude: ["Resources", "Macap.app", "dist"], sources: ["main.swift"],
                                swiftSettings: [.unsafeFlags(["-swift-version", "5"])])]
)
