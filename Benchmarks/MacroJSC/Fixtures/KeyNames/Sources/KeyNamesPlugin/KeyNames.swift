import SwiftCompilerPlugin
import SwiftSyntax
import SwiftSyntaxBuilder
import SwiftSyntaxMacros

struct KeyNames: MemberMacro {
    static func expansion(
        of node: AttributeSyntax,
        providingMembersOf declaration: some DeclGroupSyntax,
        conformingTo protocols: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws -> [DeclSyntax] {
        var names: [String] = []
        for member in declaration.memberBlock.members {
            guard let variable = member.decl.as(VariableDeclSyntax.self) else { continue }
            for binding in variable.bindings {
                guard binding.accessorBlock == nil,
                    let identifier = binding.pattern.as(IdentifierPatternSyntax.self)
                else { continue }
                names.append(identifier.identifier.text)
            }
        }
        let literals = names.map { String(reflecting: $0) }.joined(separator: ", ")
        return ["static let propertyNames: [String] = [\(raw: literals)]"]
    }
}

@main
struct Plugin: CompilerPlugin {
    let providingMacros: [Macro.Type] = [KeyNames.self]
}
