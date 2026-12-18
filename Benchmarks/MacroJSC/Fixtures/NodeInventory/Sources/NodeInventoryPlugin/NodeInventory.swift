import SwiftCompilerPlugin
import SwiftSyntax
import SwiftSyntaxMacros

struct NodeInventory: ExpressionMacro {
    private final class Inventory: SyntaxVisitor {
        var identifiers = 0
        var literals = 0

        override func visit(_ token: TokenSyntax) -> SyntaxVisitorContinueKind {
            switch token.tokenKind {
            case .identifier: identifiers += 1
            case .integerLiteral, .floatLiteral, .stringSegment: literals += 1
            default: break
            }
            return .visitChildren
        }
    }

    static func expansion(
        of node: some FreestandingMacroExpansionSyntax,
        in context: some MacroExpansionContext
    ) throws -> ExprSyntax {
        let inventory = Inventory(viewMode: .sourceAccurate)
        for argument in node.arguments { inventory.walk(argument.expression) }
        return ExprSyntax(IntegerLiteralExprSyntax(literal: .integerLiteral("\(1000 * inventory.identifiers + inventory.literals)")))
    }
}

@main
struct Plugin: CompilerPlugin {
    let providingMacros: [Macro.Type] = [NodeInventory.self]
}
