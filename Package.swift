// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "NXLauncherPlus",
    platforms: [.macOS("26.0")],
    products: [
        .executable(name: "NXLauncherPlus", targets: ["NXLauncherPlus"]),
        // Injected into a game's dmhost (DYLD_INSERT_LIBRARIES) to feed remote controllers and touch
        .library(name: "NXRemote", type: .dynamic, targets: ["NXRemote"]),
    ],
    targets: [
        .target(
            name: "CEnet",
            path: "Sources/CEnet",
            exclude: ["LICENSE"],
            cSettings: [
                .define("HAS_FCNTL", to: "1"), .define("HAS_IOCTL", to: "1"), .define("HAS_POLL", to: "1"),
                .define("HAS_GETADDRINFO", to: "1"), .define("HAS_GETNAMEINFO", to: "1"),
                .define("HAS_INET_PTON", to: "1"), .define("HAS_INET_NTOP", to: "1"),
                .define("HAS_MSGHDR_FLAGS", to: "1"), .define("HAS_SOCKLEN_T", to: "1"),
                .unsafeFlags(["-w"]),
            ]
        ),
        .target(
            name: "CNanors",
            path: "Sources/CNanors",
            exclude: ["LICENSE"],
            cSettings: [.unsafeFlags(["-w", "-O3"])]
        ),
        .target(
            name: "NXRemote",
            path: "Sources/NXRemote",
            linkerSettings: [.linkedLibrary("objc"), .linkedFramework("CoreFoundation")]
        ),
        // Declarations of CoreGraphics' virtual display classes, for the displays streamed games play on
        .target(
            name: "CVirtualDisplay",
            path: "Sources/CVirtualDisplay",
            linkerSettings: [.linkedFramework("CoreGraphics")]
        ),
        // SDL3 from Homebrew (`brew install sdl3`), for controllers macOS's GameController framework does not read
        .systemLibrary(
            name: "CSDL3",
            path: "Sources/CSDL3",
            pkgConfig: "sdl3",
            providers: [.brew(["sdl3"])]
        ),
        .executableTarget(
            name: "NXLauncherPlus",
            dependencies: ["CEnet", "CNanors", "CVirtualDisplay", "CSDL3"],
            path: "Sources/NXLauncherPlus",
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("GameController"),
                .linkedFramework("IOKit"),
            ]
        ),
        .testTarget(
            name: "NXLauncherPlusTests",
            dependencies: ["NXLauncherPlus"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
