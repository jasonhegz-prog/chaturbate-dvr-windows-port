// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "ChaturbateDVR",
    platforms: [
        .macOS(.v26)
    ],
    products: [
        .executable(
            name: "ChaturbateDVR",
            targets: ["ChaturbateDVR"]
        ),
    ],
    dependencies: [],
    targets: [
        // SQLite amalgamation, used on Windows/Linux where the system SQLite3 module is unavailable.
        .target(
            name: "CSQLite",
            path: "Sources/CSQLite",
            cSettings: [
                .define("SQLITE_THREADSAFE", to: "1"),
                .define("SQLITE_OMIT_LOAD_EXTENSION"),
            ]
        ),
        .executableTarget(
            name: "ChaturbateDVR",
            dependencies: [
                .target(name: "CSQLite", condition: .when(platforms: [.windows, .linux])),
            ],
            resources: [
                .copy("WebServer/dashboard.html")
            ],
            linkerSettings: [
                // Windows: build a GUI-subsystem executable (no console window).
                .unsafeFlags(["-Xlinker", "/SUBSYSTEM:WINDOWS", "-Xlinker", "/ENTRY:mainCRTStartup"], .when(platforms: [.windows])),
                .linkedLibrary("ws2_32", .when(platforms: [.windows])),
                .linkedLibrary("shell32", .when(platforms: [.windows])),
                .linkedLibrary("user32", .when(platforms: [.windows])),
                .linkedLibrary("ole32", .when(platforms: [.windows])),
            ]
        ),
        .testTarget(
            name: "ChaturbateDVRTests",
            dependencies: [
                "ChaturbateDVR",
                .target(name: "CSQLite", condition: .when(platforms: [.windows, .linux])),
            ]
        ),
    ],
    swiftLanguageModes: [.v5]
)
