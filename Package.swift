// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "amux",
    platforms: [.macOS(.v13)],
    products: [
        // One executable for every role: CLI, terminal viewer, background host, sidebar.
        .executable(name: "amux", targets: ["Amux"]),
    ],
    targets: [
        .target(name: "AmuxProtocol"),
        .target(name: "AmuxHostCore", dependencies: ["AmuxProtocol"]),
        .target(name: "AmuxTerminal", dependencies: ["AmuxProtocol"]),
        .target(name: "AmuxSidebar", dependencies: ["AmuxProtocol", "AmuxTerminal"]),
        .target(name: "AmuxSetup", dependencies: ["AmuxProtocol"]),
        .executableTarget(name: "Amux", dependencies: ["AmuxProtocol", "AmuxHostCore", "AmuxTerminal", "AmuxSidebar", "AmuxSetup"]),
        .testTarget(name: "AmuxProtocolTests", dependencies: ["AmuxProtocol"]),
        .testTarget(name: "AmuxHostCoreTests", dependencies: ["AmuxHostCore", "AmuxProtocol"]),
        .testTarget(name: "AmuxSidebarTests", dependencies: ["AmuxSidebar", "AmuxProtocol", "AmuxTerminal"]),
        .testTarget(name: "AmuxSetupTests", dependencies: ["AmuxSetup", "AmuxProtocol"]),
    ]
)
