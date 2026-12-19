// The counterpart of DonorPlugin that uses as little as a plugin can. wasm-opt
// specializes shared functions to the callers a module has, so a plugin that
// calls few of them contains different bodies than one that calls many.

import SwiftCompilerPlugin
import SwiftSyntax
import SwiftSyntaxMacros

struct CountArguments: ExpressionMacro {
    static func expansion(of node: some FreestandingMacroExpansionSyntax, in context: some MacroExpansionContext) throws -> ExprSyntax {
        "\(raw: node.arguments.count)"
    }
}

@main
struct MinimalDonorPlugin: CompilerPlugin {
    let providingMacros: [Macro.Type] = [CountArguments.self]
}
