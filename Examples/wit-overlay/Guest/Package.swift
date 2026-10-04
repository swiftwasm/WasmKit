// swift-tools-version:6.0

import PackageDescription

let package = Package(
    name: "Guest",
    dependencies: [
        .package(name: "WasmKit", path: "../../../")
    ],
    targets: [
        .executableTarget(
            name: "Greeter",
            dependencies: [
                .product(name: "_CabiShims", package: "WasmKit")
            ],
            exclude: ["wit"],
            swiftSettings: [
                .enableExperimentalFeature("Extern")
            ],
            linkerSettings: [
                // Build a reactor module: the host calls the exports directly instead of running `_start`.
                .unsafeFlags(["-Xclang-linker", "-mexec-model=reactor"]),
                // The overlay defines its exports with `@_cdecl`, which the linker does not export by itself.
                .unsafeFlags(["-Xlinker", "--export-all"]),
            ],
            plugins: [
                .plugin(name: "WITOverlayPlugin", package: "WasmKit")
            ]
        )
    ],
    // The generated overlay does not build under the Swift 6 language mode yet.
    swiftLanguageModes: [.v5]
)
