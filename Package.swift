// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "IUA", platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "AgentCore", targets: ["AgentCore"]),
        .library(name: "DSHBridge", targets: ["DSHBridge"])
    ],
    targets: [
        .target(name: "AgentCore", linkerSettings: [.linkedLibrary("sqlite3")]),
        .target(name: "DSHBridge", dependencies: ["AgentCore"]),
        .testTarget(name: "AgentCoreTests", dependencies: ["AgentCore","DSHBridge"],
                    resources: [.copy("reference.jsonl")])
    ]
)
