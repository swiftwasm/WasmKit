// swift-tools-version:6.0
// General Swift workloads whose interpreter profiles, together with those of
// C, C++ and Rust programs, choose the instruction sequences WasmKit fuses.
// See README.md.
import PackageDescription

let names = ["text", "coll", "json", "lang", "oop", "num", "found", "mixed"]
let package = Package(
    name: "FusedSequenceCorpus",
    dependencies: [.package(url: "https://github.com/apple/swift-protobuf.git", from: "1.33.0")],
    targets: names.map { .executableTarget(name: $0, swiftSettings: [.swiftLanguageMode(.v5)]) } + [
        .executableTarget(
            name: "proto", dependencies: [.product(name: "SwiftProtobuf", package: "swift-protobuf")],
            swiftSettings: [.swiftLanguageMode(.v5)])
    ])
