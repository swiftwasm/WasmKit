// swift-tools-version: 6.0
import PackageDescription
func p(_ names: String...) -> [Target.Dependency] { names.map { .product(name: $0, package: "swift-syntax") } }
let mmio: [SwiftSetting] = [.swiftLanguageMode(.v6), .enableUpcomingFeature("ExistentialAny"), .enableUpcomingFeature("InternalImportsByDefault"), .enableUpcomingFeature("MemberImportVisibility")]
let package = Package(name: "RealMacros", dependencies: [.package(path: "swift-syntax")], targets: [
  .executableTarget(name: "TestingMacros", dependencies: p("SwiftDiagnostics", "SwiftSyntax", "SwiftSyntaxBuilder", "SwiftParser", "SwiftSyntaxMacros", "SwiftCompilerPlugin"),
    swiftSettings: [.define("SWT_NO_LIBRARY_MACRO_PLUGINS"), .enableUpcomingFeature("ExistentialAny"), .enableExperimentalFeature("AccessLevelOnImport"), .enableUpcomingFeature("InternalImportsByDefault"), .enableUpcomingFeature("MemberImportVisibility")]),
  .executableTarget(name: "FoundationMacros", dependencies: p("SwiftSyntax", "SwiftSyntaxMacros", "SwiftOperators", "SwiftParser", "SwiftParserDiagnostics", "SwiftCompilerPlugin"),
    swiftSettings: [.enableExperimentalFeature("AccessLevelOnImport"), .enableUpcomingFeature("InferSendableFromCaptures"), .enableUpcomingFeature("MemberImportVisibility")]),
  .executableTarget(name: "ObservationMacros", dependencies: p("SwiftDiagnostics", "SwiftSyntaxBuilder", "SwiftSyntax", "SwiftSyntaxMacros", "SwiftCompilerPlugin")),
  .target(name: "MMIOUtilities", swiftSettings: mmio),
  .executableTarget(name: "MMIOMacros", dependencies: ["MMIOUtilities"] + p("SwiftCompilerPlugin", "SwiftDiagnostics", "SwiftOperators", "SwiftSyntax", "SwiftSyntaxBuilder", "SwiftSyntaxMacroExpansion", "SwiftSyntaxMacros"), swiftSettings: mmio),
], swiftLanguageModes: [.v5])
