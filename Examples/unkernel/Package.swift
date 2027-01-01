// swift-tools-version:6.3
import PackageDescription

let package = Package(
    name: "unkernel",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(path: "../../")
    ],
    targets: [
        // libslirp: user-mode networking (NAT, DHCP, DNS) for the guest's kwnet.
        .systemLibrary(
            name: "CSlirp",
            pkgConfig: "slirp",
            providers: [.apt(["libslirp-dev"]), .brew(["libslirp"])]
        ),
        .executableTarget(
            name: "unkernel-wasmkit",
            dependencies: [
                .product(name: "WasmKit", package: "WasmKit"),
                .product(name: "WasmParser", package: "WasmKit"),
                "CSlirp",
            ]
        ),
    ]
)
