// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Janus",
    platforms: [
        .macOS(.v26),
    ],
    products: [
        .library(name: "JanusProtocol", targets: ["JanusProtocol"]),
        .library(name: "JanusPolicy", targets: ["JanusPolicy"]),
        .library(name: "JanusTransport", targets: ["JanusTransport"]),
        .library(name: "JanusHostCore", targets: ["JanusHostCore"]),
        .library(name: "JanusCapabilityAX", targets: ["JanusCapabilityAX"]),
        .library(name: "JanusCapabilityIdentity", targets: ["JanusCapabilityIdentity"]),
        .library(name: "JanusCapabilityCapture", targets: ["JanusCapabilityCapture"]),
        .library(name: "JanusCapabilityAppleEvents", targets: ["JanusCapabilityAppleEvents"]),
        .library(name: "JanusCapabilityWorkspace", targets: ["JanusCapabilityWorkspace"]),
        .library(name: "JanusCapabilityInput", targets: ["JanusCapabilityInput"]),
        .library(name: "JanusCapabilityTCC", targets: ["JanusCapabilityTCC"]),
        .library(name: "JanusLauncherCore", targets: ["JanusLauncherCore"]),
        .executable(name: "JanusHostApp", targets: ["JanusHostApp"]),
        .executable(name: "janus", targets: ["JanusCLI"]),
        .executable(name: "janus-mcp", targets: ["JanusMCP"]),
        .executable(name: "janus-launcher", targets: ["JanusLauncher"]),
        .executable(name: "JanusTestTargetApp", targets: ["JanusTestTargetApp"]),
    ],
    targets: [
        // Layer 1 — Pure Foundation / policy logic (zero GUI or TCC imports)
        .target(
            name: "JanusProtocol",
            dependencies: []
        ),
        .target(
            name: "JanusPolicy",
            dependencies: ["JanusProtocol"]
        ),

        // Layer 2 — AF_UNIX framing, peer authentication, SCM_RIGHTS
        .target(
            name: "JanusTransport",
            dependencies: ["JanusProtocol"]
        ),

        // Layer 3 — Host pipeline, per-PID worker pool, static capabilities
        .target(
            name: "JanusHostCore",
            dependencies: ["JanusProtocol", "JanusPolicy", "JanusTransport"]
        ),
        .target(
            name: "JanusCapabilityIdentity",
            dependencies: ["JanusHostCore", "JanusProtocol", "JanusPolicy"]
        ),
        .target(
            name: "JanusCapabilityAX",
            dependencies: ["JanusHostCore", "JanusProtocol", "JanusPolicy", "JanusCapabilityIdentity"]
        ),
        .target(
            name: "JanusCapabilityCapture",
            dependencies: ["JanusHostCore", "JanusProtocol", "JanusPolicy", "JanusTransport", "JanusCapabilityIdentity"]
        ),
        .target(
            name: "JanusCapabilityAppleEvents",
            dependencies: ["JanusHostCore", "JanusProtocol", "JanusPolicy"]
        ),
        .target(
            name: "JanusCapabilityWorkspace",
            dependencies: ["JanusHostCore", "JanusProtocol", "JanusPolicy"]
        ),
        .target(
            name: "JanusCapabilityInput",
            dependencies: ["JanusHostCore", "JanusProtocol", "JanusPolicy"]
        ),
        .target(
            name: "JanusCapabilityTCC",
            dependencies: ["JanusHostCore", "JanusProtocol", "JanusPolicy"],
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedFramework("Security"),
            ]
        ),
        .target(
            name: "JanusLauncherCore",
            dependencies: ["JanusProtocol", "JanusPolicy"]
        ),

        // Layer 4 — Thin CLI/MCP adapters & signed SwiftUI host app
        .binaryTarget(
            name: "Sparkle",
            url: "https://github.com/sparkle-project/Sparkle/releases/download/2.11.0/Sparkle-for-Swift-Package-Manager.zip",
            checksum: "f5328479d1cc4474e22ee872b4bba05f1db736490aedf9edfa50cf07f98a6c15"
        ),
        .executableTarget(
            name: "JanusHostApp",
            dependencies: [
                "JanusProtocol",
                "JanusPolicy",
                "JanusTransport",
                "JanusHostCore",
                "JanusCapabilityAX",
                "JanusCapabilityIdentity",
                "JanusCapabilityCapture",
                "JanusCapabilityAppleEvents",
                "JanusCapabilityWorkspace",
                "JanusCapabilityInput",
                "JanusCapabilityTCC",
                "Sparkle",
            ],
            linkerSettings: [
                .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"]),
            ]
        ),
        .executableTarget(
            name: "JanusCLI",
            dependencies: ["JanusProtocol", "JanusPolicy", "JanusTransport"]
        ),
        .executableTarget(
            name: "JanusMCP",
            dependencies: ["JanusProtocol", "JanusTransport"]
        ),
        .executableTarget(
            name: "JanusLauncher",
            dependencies: ["JanusLauncherCore", "JanusProtocol"]
        ),

        // Controllable synthetic test target app (fixture only)
        .executableTarget(
            name: "JanusTestTargetApp",
            dependencies: [],
            path: "Fixtures/JanusTestTargetApp"
        ),

        // Tests
        .testTarget(
            name: "JanusProtocolTests",
            dependencies: ["JanusProtocol"]
        ),
        .testTarget(
            name: "JanusPolicyTests",
            dependencies: ["JanusPolicy", "JanusProtocol"]
        ),
        .testTarget(
            name: "JanusTransportTests",
            dependencies: ["JanusTransport", "JanusProtocol"]
        ),
        .testTarget(
            name: "JanusHostCoreTests",
            dependencies: ["JanusHostCore", "JanusCapabilityAX", "JanusCapabilityCapture", "JanusProtocol", "JanusPolicy", "JanusTransport"]
        ),
        .testTarget(
            name: "JanusMCPTests",
            dependencies: ["JanusProtocol", "JanusPolicy", "JanusTransport", "JanusHostCore", "JanusMCP"]
        ),
        .testTarget(
            name: "JanusAppleEventsTests",
            dependencies: ["JanusCapabilityAppleEvents", "JanusHostCore", "JanusProtocol", "JanusPolicy"]
        ),
        .testTarget(
            name: "JanusWorkspaceTests",
            dependencies: ["JanusCapabilityWorkspace", "JanusHostCore", "JanusProtocol", "JanusPolicy"]
        ),
        .testTarget(
            name: "JanusLauncherTests",
            dependencies: ["JanusLauncherCore", "JanusProtocol", "JanusPolicy"]
        ),
        .testTarget(
            name: "JanusInputTests",
            dependencies: ["JanusCapabilityInput", "JanusHostCore", "JanusProtocol", "JanusPolicy"]
        ),
        .testTarget(
            name: "JanusTCCTests",
            dependencies: ["JanusCapabilityTCC", "JanusHostCore", "JanusProtocol", "JanusPolicy"],
            linkerSettings: [
                .linkedLibrary("sqlite3"),
            ]
        ),
    ]
)
