// swift-tools-version:6.0

import PackageDescription

let package = Package(
    name: "Geometry",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(name: "WasmKit", path: "../../")
    ],
    targets: [
        .target(
            name: "Geometry",
            dependencies: [
                .product(name: "WITMarker", package: "WasmKit")
            ]
        )
    ]
)
