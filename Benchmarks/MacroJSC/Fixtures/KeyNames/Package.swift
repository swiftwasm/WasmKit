// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "KeyNamesFixture",
    dependencies: [.package(path: "../swift-syntax")],
    targets: [
        .executableTarget(
            name: "KeyNamesPlugin",
            dependencies: [
                .product(name: "SwiftCompilerPlugin", package: "swift-syntax"),
                .product(name: "SwiftSyntax", package: "swift-syntax"),
                .product(name: "SwiftSyntaxBuilder", package: "swift-syntax"),
                .product(name: "SwiftSyntaxMacros", package: "swift-syntax"),
            ]
        )
    ]
)
