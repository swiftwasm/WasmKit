// swift-tools-version: 6.0
// swift-plugin-server from swiftlang/swift (tools/swift-plugin-server), with an engine chosen by $WASM_MACRO_ENGINE.
import Foundation
import PackageDescription

/// The WasmKit checkout to build against. Set WASMKIT_MAIN for one without the changes of this branch.
let wasmKit = Context.environment["WASMKIT_PATH"] ?? "../../.."
let wasmKitName = URL(fileURLWithPath: wasmKit, relativeTo: URL(fileURLWithPath: Context.packageDirectory + "/")).standardizedFileURL.lastPathComponent
let deps = Context.environment["SERVER_DEPS"] ?? "../.work/server-deps"
var settings: [SwiftSetting] = [.define("SWIFT_PLUGIN_SERVER_SUPPORTS_WASM")]
if Context.environment["WASMKIT_MAIN"] != nil { settings.append(.define("WASMKIT_MAIN")) }

let package = Package(
  name: "swift-plugin-server",
  platforms: [.macOS(.v15)],
  dependencies: [
    .package(path: "\(deps)/swift-syntax"),
    .package(path: "\(deps)/swift-system"),
    .package(path: wasmKit),
  ],
  targets: [
    .executableTarget(
      name: "swift-plugin-server",
      dependencies: [
        "CJSC",
        .product(name: "_SwiftCompilerPluginMessageHandling", package: "swift-syntax"),
        .product(name: "_SwiftLibraryPluginProvider", package: "swift-syntax"),
        .product(name: "SystemPackage", package: "swift-system"),
        .product(name: "WASI", package: wasmKitName),
        .product(name: "WasmKit", package: wasmKitName),
        .product(name: "WasmKitWASI", package: wasmKitName),
      ],
      swiftSettings: settings
    ),
    .target(name: "CJSC"),
  ]
)
