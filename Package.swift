// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "DuskFactory",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "dusk", targets: ["dusk"]),
        .executable(name: "dusk-service", targets: ["dusk-service"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift", exact: "7.12.1"),
        .package(url: "https://github.com/groue/GRDBSnapshotTesting", exact: "0.4.2"),
        .package(url: "https://github.com/pointfreeco/swift-composable-architecture", exact: "1.27.1"),
    ],
    targets: [
        .target(name: "DuskInterface"),
        .target(
            name: "DuskService",
            dependencies: [
                "DuskInterface",
                .product(name: "ComposableArchitecture", package: "swift-composable-architecture"),
                .product(name: "GRDB", package: "GRDB.swift"),
            ]
        ),
        .executableTarget(name: "dusk", dependencies: ["DuskInterface"]),
        .executableTarget(name: "dusk-service", dependencies: ["DuskService"]),
        .testTarget(
            name: "DuskServiceTests",
            dependencies: [
                "DuskService",
                .product(name: "GRDBSnapshotTesting", package: "GRDBSnapshotTesting"),
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)
