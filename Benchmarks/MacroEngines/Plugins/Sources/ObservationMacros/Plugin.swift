// Added for the benchmark: the toolchain builds ObservationMacros as a library
// plugin, so it has no executable entry point of its own.
import SwiftCompilerPlugin
import SwiftSyntaxMacros

@main
struct ObservationMacrosPlugin: CompilerPlugin {
  let providingMacros: [Macro.Type] = [ObservableMacro.self, ObservationTrackedMacro.self, ObservationIgnoredMacro.self]
}
