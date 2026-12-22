// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "ToolLedger",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "ToolLedgerApp", targets: ["ToolLedgerApp"]),
        .executable(name: "toolledger", targets: ["ToolLedgerCLI"]),
    ],
    targets: [
        .target(name: "ToolLedgerCore"),
        .executableTarget(name: "ToolLedgerApp", dependencies: ["ToolLedgerCore"]),
        .executableTarget(name: "ToolLedgerCLI", dependencies: ["ToolLedgerCore"]),
        .testTarget(name: "ToolLedgerCoreTests", dependencies: ["ToolLedgerCore"]),
    ]
)
