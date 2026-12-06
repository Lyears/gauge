// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Gauge",
    platforms: [
        .macOS(.v13),
    ],
    products: [
        .library(name: "GaugeCore", targets: ["GaugeCore"]),
        .library(name: "GaugeProviders", targets: ["GaugeProviders"]),
        .library(name: "GaugeUI", targets: ["GaugeUI"]),
        .executable(name: "Gauge", targets: ["Gauge"]),
    ],
    targets: [
        .target(
            name: "GaugeCore",
            linkerSettings: [
                .linkedLibrary("sqlite3"),
            ]
        ),
        .target(
            name: "GaugeProviders",
            dependencies: ["GaugeCore"]
        ),
        .target(
            name: "GaugeUI",
            dependencies: ["GaugeCore"]
        ),
        .executableTarget(
            name: "Gauge",
            dependencies: ["GaugeCore", "GaugeProviders", "GaugeUI"]
        ),
        .testTarget(
            name: "GaugeTests",
            dependencies: ["GaugeCore", "GaugeProviders", "GaugeUI"],
            linkerSettings: [
                .linkedLibrary("sqlite3"),
            ]
        ),
    ]
)
