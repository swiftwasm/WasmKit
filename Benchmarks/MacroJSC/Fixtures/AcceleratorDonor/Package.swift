// swift-tools-version: 5.9
import PackageDescription

let products = [
    "SwiftBasicFormat", "SwiftCompilerPlugin", "SwiftDiagnostics", "SwiftOperators", "SwiftParser", "SwiftParserDiagnostics",
    "SwiftSyntax", "SwiftSyntaxBuilder", "SwiftSyntaxMacros", "SwiftSyntaxMacroExpansion",
]

let package = Package(
    name: "AcceleratorDonor",
    dependencies: [.package(path: "../swift-syntax")],
    targets: [
        .executableTarget(name: "DonorPlugin", dependencies: products.map { .product(name: $0, package: "swift-syntax") }),
        .executableTarget(
            name: "MinimalDonorPlugin",
            dependencies: ["SwiftCompilerPlugin", "SwiftSyntax", "SwiftSyntaxMacros"].map { .product(name: $0, package: "swift-syntax") }),
    ]
)
