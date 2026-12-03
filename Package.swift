// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "VibeCharge",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "vcharge", targets: ["vcharge"]),
        .executable(name: "vchargd", targets: ["vchargd"]),
        .executable(name: "VibeChargeApp", targets: ["VibeChargeApp"]),
        .executable(name: "vcharge-spike", targets: ["vcharge-spike"]),
        .executable(name: "vcharge-smc-experiment", targets: ["vcharge-smc-experiment"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.5.0"),
    ],
    targets: [
        // Pure Swift: models, settings catalogue, policy engine, protocols, simulated hardware. No IOKit.
        .target(name: "VibeChargeCore"),

        // Real hardware access: SMC, IOKit battery telemetry, macOS native charge limit (MCL), backends.
        .target(
            name: "VibeChargeHardware",
            dependencies: ["VibeChargeCore"],
            linkerSettings: [.linkedFramework("IOKit")]
        ),

        // OS integrations: sleep assertions, sleep/wake events, wake timers, power modes, energy per app.
        .target(
            name: "VibeChargeSystem",
            dependencies: ["VibeChargeCore"],
            linkerSettings: [.linkedFramework("IOKit")]
        ),

        // Schedule engine (F08): recurrence, next-run computation, due/catch-up logic, persistence.
        .target(name: "VibeChargeSchedule", dependencies: ["VibeChargeCore"]),

        // Telemetry history (SQLite) for graphs and `vcharge history`.
        .target(
            name: "VibeChargeHistory",
            dependencies: ["VibeChargeCore"],
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),

        // Local HTTP API (PID §6.8). Depends only on Core; the daemon injects a request handler.
        .target(name: "VibeChargeHTTP", dependencies: ["VibeChargeCore"]),

        // Daemon service (API implementation), config store, transports (in-process, XPC).
        .target(name: "VibeChargeDaemonKit", dependencies: ["VibeChargeCore", "VibeChargeSchedule"]),

        // CLI command definitions (library so they can be tested).
        .target(
            name: "VibeChargeCLI",
            dependencies: [
                "VibeChargeCore",
                "VibeChargeDaemonKit",
                "VibeChargeSchedule",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),

        // Menu bar app UI (library for testability) + app executable.
        .target(name: "VibeChargeUI", dependencies: ["VibeChargeCore", "VibeChargeDaemonKit"]),
        .executableTarget(name: "VibeChargeApp", dependencies: ["VibeChargeUI"]),

        .executableTarget(name: "vcharge", dependencies: ["VibeChargeCLI"]),
        .executableTarget(
            name: "vchargd",
            dependencies: ["VibeChargeDaemonKit", "VibeChargeHardware", "VibeChargeSystem", "VibeChargeHistory",
                           "VibeChargeHTTP", "VibeChargeSchedule"]
        ),
        .executableTarget(name: "vcharge-spike", dependencies: ["VibeChargeHardware"]),
        .executableTarget(name: "vcharge-smc-experiment", dependencies: ["VibeChargeCore", "VibeChargeHardware"]),

        .testTarget(name: "VibeChargeCoreTests", dependencies: ["VibeChargeCore"]),
        .testTarget(
            name: "VibeChargeHardwareTests",
            dependencies: ["VibeChargeHardware", "VibeChargeCore"],
            resources: [.copy("Fixtures")]
        ),
        .testTarget(name: "VibeChargeSystemTests", dependencies: ["VibeChargeSystem", "VibeChargeCore"]),
        .testTarget(name: "VibeChargeScheduleTests", dependencies: ["VibeChargeSchedule", "VibeChargeCore"]),
        .testTarget(name: "VibeChargeHistoryTests", dependencies: ["VibeChargeHistory", "VibeChargeCore"]),
        .testTarget(name: "VibeChargeHTTPTests", dependencies: ["VibeChargeHTTP", "VibeChargeCore"]),
        .testTarget(name: "VibeChargeDaemonKitTests", dependencies: ["VibeChargeDaemonKit", "VibeChargeSchedule"]),
        .testTarget(name: "VibeChargeCLITests", dependencies: ["VibeChargeCLI"]),
        .testTarget(name: "VibeChargeUITests", dependencies: ["VibeChargeUI", "VibeChargeCore"]),
    ]
)
