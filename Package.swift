// swift-tools-version: 5.10
// Macap: one app file plus the pure frame scheduler; frame interpolation comes from macOS 26 (VideoToolbox).
import PackageDescription
let package = Package(
    name: "Macap",
    platforms: [.macOS("26.0")],
    targets: [.executableTarget(name: "Macap",
                                path: ".", exclude: ["Resources", "Macap.app", "dist"], sources: ["main.swift", "Scheduler.swift", "Sound.swift"],
                                swiftSettings: [.unsafeFlags(["-swift-version", "5"])])]
)
