// swift-tools-version: 6.1
// swift-mmio's MMIO library and a file of @RegisterBlock uses, with a prebuilt macro plugin given by $MMIO_PLUGIN_FLAGS.
import PackageDescription

let flags: [SwiftSetting] = [.unsafeFlags(Context.environment["MMIO_PLUGIN_FLAGS"]!.split(separator: " ").flatMap { ["-Xfrontend", String($0)] })]
let package = Package(name: "client", targets: [
  .executableTarget(name: "MMIOMacrosExample", dependencies: ["MMIO"], swiftSettings: flags),
  .target(name: "MMIO", dependencies: ["MMIOVolatile"], swiftSettings: flags),
  .systemLibrary(name: "MMIOVolatile"),
])
