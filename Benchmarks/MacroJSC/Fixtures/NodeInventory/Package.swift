// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "NodeInventoryFixture",
    dependencies: [.package(path: "../swift-syntax")],
    targets: [
        .executableTarget(
            name: "NodeInventoryPlugin",
            dependencies: [
                .product(name: "SwiftCompilerPlugin", package: "swift-syntax"),
                .product(name: "SwiftSyntax", package: "swift-syntax"),
                .product(name: "SwiftSyntaxMacros", package: "swift-syntax"),
            ]
        )
    ]
)
