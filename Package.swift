// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "WristCore",
    platforms: [
        .watchOS(.v10),
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(name: "WristCore", targets: ["WristCore"]),
    ],
    dependencies: [
        .package(url: "https://github.com/open-spaced-repetition/swift-fsrs", exact: "6.0.0"),
    ],
    targets: [
        .systemLibrary(name: "CSQLite", path: "Sources/CSQLite"),
        .target(
            name: "FSRSAdapter",
            dependencies: [.product(name: "FSRS", package: "swift-fsrs")],
            path: "Sources/FSRSAdapter"
        ),
        .target(
            name: "WristCore",
            dependencies: [
                "CSQLite",
                "FSRSAdapter",
            ],
            path: "Sources/WristCore"
        ),
        .testTarget(
            name: "WristCoreTests",
            dependencies: ["WristCore", "CSQLite"],
            path: "Tests/WristCoreTests"
        ),
    ]
)
