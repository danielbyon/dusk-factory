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
        .package(url: "https://github.com/apple/swift-argument-parser", exact: "1.8.2"),
        .package(url: "https://github.com/apple/swift-log", exact: "1.18.0"),
        .package(url: "https://github.com/groue/GRDB.swift", exact: "7.12.1"),
        .package(url: "https://github.com/groue/GRDBSnapshotTesting", exact: "0.4.2"),
        .package(url: "https://github.com/pointfreeco/swift-clocks", exact: "1.1.2"),
        .package(url: "https://github.com/pointfreeco/swift-composable-architecture", exact: "1.27.1"),
        .package(url: "https://github.com/pointfreeco/swift-concurrency-extras", exact: "1.4.3"),
        .package(url: "https://github.com/pointfreeco/swift-custom-dump", exact: "1.7.3"),
        .package(url: "https://github.com/pointfreeco/swift-dependencies", exact: "1.17.2"),
        .package(url: "https://github.com/pointfreeco/swift-snapshot-testing", exact: "1.19.7"),
    ],
    targets: [
        .target(name: "DuskInterface"),
        .target(
            name: "DuskService",
            dependencies: [
                "DuskInterface",
                .product(name: "Clocks", package: "swift-clocks"),
                .product(name: "ComposableArchitecture", package: "swift-composable-architecture"),
                .product(name: "Dependencies", package: "swift-dependencies"),
                .product(name: "GRDB", package: "GRDB.swift"),
                .product(name: "Logging", package: "swift-log"),
            ]
        ),
        .executableTarget(
            name: "dusk",
            dependencies: [
                "DuskInterface",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        .executableTarget(name: "dusk-service", dependencies: ["DuskInterface", "DuskService"]),
        .testTarget(
            name: "DuskServiceTests",
            dependencies: [
                "DuskInterface",
                "DuskService",
                .product(name: "Clocks", package: "swift-clocks"),
                .product(name: "ComposableArchitecture", package: "swift-composable-architecture"),
                .product(name: "ConcurrencyExtras", package: "swift-concurrency-extras"),
                .product(name: "CustomDump", package: "swift-custom-dump"),
                .product(name: "Dependencies", package: "swift-dependencies"),
                .product(name: "GRDB", package: "GRDB.swift"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "GRDBSnapshotTesting", package: "GRDBSnapshotTesting"),
                .product(name: "SnapshotTesting", package: "swift-snapshot-testing"),
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)
