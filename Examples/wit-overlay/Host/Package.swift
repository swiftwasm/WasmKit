// swift-tools-version:6.0

import PackageDescription

let package = Package(
    name: "Host",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(name: "WasmKit", path: "../../../")
    ],
    targets: [
        .executableTarget(
            name: "GreeterHost",
            dependencies: [
                .product(name: "WasmKit", package: "WasmKit"),
                .product(name: "WasmKitWASI", package: "WasmKit"),
            ]
        )
    ]
)
