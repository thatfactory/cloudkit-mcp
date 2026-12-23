// swift-tools-version:6.4
import PackageDescription

let strict: [SwiftSetting] = [
    .treatAllWarnings(as: .error),
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("InferIsolatedConformances"),
    .enableUpcomingFeature("InternalImportsByDefault"),
    .enableUpcomingFeature("MemberImportVisibility"),
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
]
let package = Package(
    name: "CloudKitMCP",
    platforms: [.macOS(.v26)],
    products: [.executable(name: "cloudkit-mcp", targets: ["CloudKitMCP"])],
    dependencies: [
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", exact: "1.0.0"),
        .package(url: "https://github.com/apple/swift-http-types.git", from: "1.8.0"),
        .package(url: "https://github.com/thatfactory/applogger.git", from: "1.1.2"),
    ],
    targets: [
        .executableTarget(
            name: "CloudKitMCP",
            dependencies: [
                .product(name: "MCP", package: "swift-sdk"),
                .product(name: "HTTPTypes", package: "swift-http-types"),
                .product(name: "HTTPTypesFoundation", package: "swift-http-types"),
                .product(name: "AppLogger", package: "applogger", condition: .when(platforms: [.macOS])),
            ],
            resources: [.copy("resources")],
            swiftSettings: strict
        ),
        .testTarget(
            name: "CloudKitMCPTests",
            dependencies: [
                "CloudKitMCP", .product(name: "HTTPTypes", package: "swift-http-types"),
                .product(name: "HTTPTypesFoundation", package: "swift-http-types"),
                .product(name: "MCP", package: "swift-sdk"),
            ], swiftSettings: strict),
    ],
    swiftLanguageModes: [.v6]
)
