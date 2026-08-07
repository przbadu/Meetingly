// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Meetingly",
    platforms: [.macOS("14.4")],
    products: [
        .library(name: "MeetinglyCore", targets: ["MeetinglyCore"]),
        .executable(name: "Meetingly", targets: ["Meetingly"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.5.0"),
        .package(url: "https://github.com/FluidInference/FluidAudio.git", from: "0.15.4"),
        .package(url: "https://github.com/sindresorhus/KeyboardShortcuts", from: "2.3.0"),
    ],
    targets: [
        .target(
            name: "MeetinglyCore",
            dependencies: [
                .product(name: "GRDB", package: "GRDB.swift"),
                .product(name: "FluidAudio", package: "FluidAudio"),
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "Meetingly",
            dependencies: [
                "MeetinglyCore",
                .product(name: "KeyboardShortcuts", package: "KeyboardShortcuts"),
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "MeetinglyCoreTests",
            dependencies: ["MeetinglyCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
