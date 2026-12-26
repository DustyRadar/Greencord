// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Greencord",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "TransportCore", targets: ["TransportCore"]),
        .library(name: "PreviewEngine", targets: ["PreviewEngine"]),
        .library(name: "QuickShareCore", targets: ["QuickShareCore"]),
        .executable(name: "Greencord", targets: ["GreencordApp"]),
        .executable(name: "greencord-watcher", targets: ["GreencordWatcher"]),
    ],
    targets: [
        .target(
            name: "GreencordFFI",
            path: "Vendor",
            sources: ["shim.c"],
            publicHeadersPath: ".",
            linkerSettings: [
                .unsafeFlags(["-LVendor", "-lgreencord_ffi"]),
                .linkedFramework("IOKit"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("Security"),
                .linkedLibrary("objc"),
                .linkedLibrary("iconv"),
            ]
        ),
        .target(
            name: "TransportCore",
            dependencies: ["GreencordFFI"],
            path: "Sources/TransportCore",
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .target(
            name: "PreviewEngine",
            dependencies: ["TransportCore"],
            path: "Sources/PreviewEngine",
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .target(
            name: "QuickShareCore",
            path: "Sources/QuickShareCore",
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ],
            linkerSettings: [
                .linkedFramework("Network"),
                .linkedFramework("CryptoKit"),
                .linkedFramework("Security"),
                .linkedFramework("UniformTypeIdentifiers"),
            ]
        ),
        .executableTarget(
            name: "GreencordApp",
            dependencies: ["TransportCore", "PreviewEngine", "QuickShareCore"],
            path: "Sources/GreencordApp",
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .executableTarget(
            name: "GreencordWatcher",
            dependencies: ["GreencordFFI"],
            path: "Sources/GreencordWatcher",
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ],
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("AppKit"),
            ]
        ),
        .testTarget(
            name: "GreencordTests",
            dependencies: ["TransportCore", "PreviewEngine", "QuickShareCore"],
            path: "Tests/GreencordTests",
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
    ]
)
