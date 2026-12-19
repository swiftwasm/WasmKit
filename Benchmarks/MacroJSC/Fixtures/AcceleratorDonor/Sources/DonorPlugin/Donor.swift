// A plugin whose only purpose is to link the parts of swift-syntax and the
// standard library that macro plugins commonly use. Nothing in it is taken from
// a plugin that an accelerator is measured with.

import SwiftBasicFormat
import SwiftCompilerPlugin
import SwiftDiagnostics
import SwiftOperators
import SwiftParser
import SwiftParserDiagnostics
import SwiftSyntax
import SwiftSyntaxBuilder
import SwiftSyntaxMacroExpansion
import SwiftSyntaxMacros

struct Remark: DiagnosticMessage, FixItMessage {
    let message: String
    let severity: DiagnosticSeverity
    var diagnosticID: MessageID { MessageID(domain: "Donor", id: "\(severity)") }
    var fixItID: MessageID { diagnosticID }
}

enum DonorError: Error, CustomStringConvertible {
    case unsupported(String, line: Int)
    var description: String {
        switch self {
        case .unsupported(let what, let line): return "\(what) is not supported (\(line))"
        }
    }
}

func report(_ text: String, _ severity: DiagnosticSeverity, at node: some SyntaxProtocol, in context: some MacroExpansionContext) {
    let remark = Remark(message: text, severity: severity)
    let fix = FixIt(message: remark, changes: [.replace(oldNode: Syntax(node), newNode: Syntax(node.trimmed))])
    let note = Note(node: Syntax(node), message: MacroExpansionErrorMessageNote(text: text))
    context.diagnose(Diagnostic(node: Syntax(node), message: remark, highlights: [Syntax(node)], notes: [note], fixIts: [fix]))
}

struct MacroExpansionErrorMessageNote: NoteMessage {
    let text: String
    var message: String { text }
    var fixItID: MessageID { MessageID(domain: "Donor", id: "note") }
    var noteID: MessageID { fixItID }
}

/// What the plugin records about a stored property or a parameter.
struct Field: Hashable, Comparable {
    var name: String
    var type: String
    var hasDefault: Bool
    static func < (lhs: Field, rhs: Field) -> Bool { (lhs.name, lhs.type) < (rhs.name, rhs.type) }
}

func fields(of group: some DeclGroupSyntax) -> [Field] {
    group.memberBlock.members.flatMap { member -> [Field] in
        guard let variable = member.decl.as(VariableDeclSyntax.self), !variable.modifiers.contains(where: { $0.name.text == "static" })
        else { return [] }
        return variable.bindings.compactMap { binding in
            guard let name = binding.pattern.as(IdentifierPatternSyntax.self)?.identifier, binding.accessorBlock == nil else { return nil }
            return Field(name: name.text, type: binding.typeAnnotation?.type.trimmedDescription ?? "Any", hasDefault: binding.initializer != nil)
        }
    }
}

final class Census: SyntaxAnyVisitor {
    var kinds: [String: Int] = [:]
    var names: Set<String> = []
    override func visitAny(_ node: Syntax) -> SyntaxVisitorContinueKind {
        kinds["\(node.kind)", default: 0] += 1
        if case .identifier(let text) = node.as(TokenSyntax.self)?.tokenKind { names.insert(text) }
        return .visitChildren
    }
}

final class Renamer: SyntaxRewriter {
    var replacements: [String: String] = [:]
    override func visit(_ token: TokenSyntax) -> TokenSyntax {
        guard let name = replacements[token.text] else { return token }
        return token.with(\.tokenKind, .identifier(name))
    }
    override func visit(_ node: DeclReferenceExprSyntax) -> ExprSyntax {
        node.baseName.text == "self" ? "copy" : super.visit(node)
    }
}

struct Describe: ExpressionMacro, CodeItemMacro {
    static func expansion(of node: some FreestandingMacroExpansionSyntax, in context: some MacroExpansionContext) throws -> ExprSyntax {
        guard let argument = node.arguments.first?.expression else { throw DonorError.unsupported("no argument", line: 1) }
        let folded = try OperatorTable.standardOperators.foldAll(argument).as(ExprSyntax.self) ?? argument
        let census = Census(viewMode: .sourceAccurate)
        census.walk(folded)
        if let literal = folded.as(StringLiteralExprSyntax.self), literal.segments.count == 1 {
            report("literal", .warning, at: literal, in: context)
        }
        if let integer = folded.as(IntegerLiteralExprSyntax.self), let value = Int(integer.literal.text.filter { $0 != "_" }) {
            return "(\(literal: value), \(literal: String(value, radix: 16)), \(literal: Double(value) / 3), \(literal: value % 2 == 0))"
        }
        let summary = census.kinds.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ",")
        return "(\(folded.trimmed), \(literal: argument.trimmedDescription), \(literal: summary))"
    }

    static func expansion(of node: some FreestandingMacroExpansionSyntax, in context: some MacroExpansionContext) throws -> [CodeBlockItemSyntax] {
        let name = context.makeUniqueName("value")
        return [
            "let \(name) = \(literal: node.arguments.map { $0.label?.text ?? "_" })",
            "guard \(name).isEmpty else { fatalError(\"unexpected\") }",
        ]
    }
}

struct Declare: DeclarationMacro {
    static func expansion(of node: some FreestandingMacroExpansionSyntax, in context: some MacroExpansionContext) throws -> [DeclSyntax] {
        guard let text = node.arguments.first?.expression.as(StringLiteralExprSyntax.self)?.representedLiteralValue else {
            throw DiagnosticsError(diagnostics: [Diagnostic(node: node, message: Remark(message: "needs a literal", severity: .error))])
        }
        let words = text.split(whereSeparator: { " ,;".contains($0) }).map { $0.trimmingPrefix(while: { $0 == "_" }) }
        let file = Parser.parse(source: text)
        let problems = ParseDiagnosticsGenerator.diagnostics(for: file)
        if file.hasError, let first = problems.first {
            report(DiagnosticsFormatter.annotatedSource(tree: file, diags: [first]), .note, at: node, in: context)
        }
        let cases = try EnumDeclSyntax("enum Words: String, CaseIterable, Codable") {
            for (index, word) in words.enumerated() where !word.isEmpty {
                try EnumCaseDeclSyntax("case \(raw: word.lowercased())\(raw: index) = \(literal: String(word))")
            }
            try VariableDeclSyntax("var next: Words?") {
                try SwitchExprSyntax("switch self") {
                    for word in words { SwitchCaseSyntax("case .\(raw: word): return nil") }
                    SwitchCaseSyntax("default: return .allCases.first")
                }
            }
        }
        return [DeclSyntax(cases.formatted(using: BasicFormat(indentationWidth: .spaces(4))).as(EnumDeclSyntax.self) ?? cases)]
    }
}

struct Members: MemberMacro, MemberAttributeMacro, ExtensionMacro {
    static func expansion(
        of node: AttributeSyntax, providingMembersOf declaration: some DeclGroupSyntax, in context: some MacroExpansionContext
    ) throws -> [DeclSyntax] {
        let fields = fields(of: declaration).sorted()
        let access = declaration.modifiers.first { ["public", "package", "internal"].contains($0.name.text) }?.name.text ?? ""
        if fields.isEmpty { report("\(node.attributeName.trimmedDescription): nothing to do", .error, at: declaration, in: context) }
        let grouped = Dictionary(grouping: fields, by: \.type).mapValues { $0.map(\.name) }
        let unique = Set(fields.map(\.type)).subtracting(["Int"]).union(["String"])
        let parameters = fields.map { "\($0.name): \($0.type)" + ($0.hasDefault ? " = .init()" : "") }.joined(separator: ", ")
        let initializer = try InitializerDeclSyntax("\(raw: access) init(\(raw: parameters))") {
            for field in fields { "self.\(raw: field.name) = \(raw: field.name)" }
        }
        let keys = try EnumDeclSyntax("enum Keys: String, CodingKey") {
            for field in fields { try EnumCaseDeclSyntax("case \(raw: field.name)") }
        }
        let function = FunctionDeclSyntax(
            name: .identifier("visit"), signature: FunctionSignatureSyntax(parameterClause: FunctionParameterClauseSyntax {
                FunctionParameterSyntax(firstName: .identifier("body"), type: TypeSyntax("(String, Any) throws -> Void"))
            })
        ) {
            for field in fields { "try? body(\(literal: field.name), \(raw: field.name))" }
            if unique.count > 1 { "print(\(literal: grouped.keys.sorted().joined(separator: "/")))" }
        }
        return [DeclSyntax(initializer), DeclSyntax(keys), DeclSyntax(function)]
    }

    static func expansion(
        of node: AttributeSyntax, attachedTo declaration: some DeclGroupSyntax, providingAttributesFor member: some DeclSyntaxProtocol,
        in context: some MacroExpansionContext
    ) throws -> [AttributeSyntax] {
        guard let function = member.as(FunctionDeclSyntax.self), function.attributes.isEmpty else { return [] }
        return ["@available(*, deprecated, message: \(literal: function.name.text))"]
    }

    static func expansion(
        of node: AttributeSyntax, attachedTo declaration: some DeclGroupSyntax, providingExtensionsOf type: some TypeSyntaxProtocol,
        conformingTo protocols: [TypeSyntax], in context: some MacroExpansionContext
    ) throws -> [ExtensionDeclSyntax] {
        guard !(declaration.inheritanceClause?.inheritedTypes.contains { $0.type.trimmedDescription == "Sendable" } ?? false) else { return [] }
        return [try ExtensionDeclSyntax("extension \(type.trimmed): Sendable {}")]
    }
}

struct Around: PeerMacro, AccessorMacro, BodyOrNothing {
    static func expansion(
        of node: AttributeSyntax, providingPeersOf declaration: some DeclSyntaxProtocol, in context: some MacroExpansionContext
    ) throws -> [DeclSyntax] {
        if let variable = declaration.as(VariableDeclSyntax.self), let binding = variable.bindings.first {
            return ["private var _\(binding.pattern.trimmed): \(binding.typeAnnotation?.type.trimmed ?? "Any")?"]
        }
        guard var function = declaration.as(FunctionDeclSyntax.self) else { throw DonorError.unsupported("\(declaration.kind)", line: 2) }
        let renamer = Renamer(viewMode: .sourceAccurate)
        renamer.replacements = [function.name.text: "original\(function.name.text.prefix(1).uppercased())\(function.name.text.dropFirst())"]
        function = renamer.visit(function).as(FunctionDeclSyntax.self) ?? function
        let isAsync = function.signature.effectSpecifiers?.trimmedDescription.contains("async") ?? false
        var parameters = Array(function.signature.parameterClause.parameters)
        if let last = parameters.popLast()?.type.as(AttributedTypeSyntax.self)?.baseType.as(FunctionTypeSyntax.self) {
            report("callback of \(last.parameters.count)", .remark, at: function.name, in: context)
        }
        for index in parameters.indices { parameters[index] = parameters[index].with(\.trailingComma, index + 1 < parameters.count ? .commaToken() : nil) }
        function.signature.parameterClause.parameters = FunctionParameterListSyntax(parameters)
        function.attributes = function.attributes.filter {
            $0.as(AttributeSyntax.self)?.attributeName.trimmedDescription != node.attributeName.trimmedDescription
        }
        function.leadingTrivia = .newline
        function.body = CodeBlockSyntax { isAsync ? "await Task.yield()" : "return" }
        return [DeclSyntax(function)]
    }

    static func expansion(
        of node: AttributeSyntax, providingAccessorsOf declaration: some DeclSyntaxProtocol, in context: some MacroExpansionContext
    ) throws -> [AccessorDeclSyntax] {
        guard let binding = declaration.as(VariableDeclSyntax.self)?.bindings.first else { return [] }
        let labels = node.arguments?.as(LabeledExprListSyntax.self)?.map { $0.label?.text ?? $0.expression.trimmedDescription } ?? []
        return [
            "get { _\(binding.pattern.trimmed) ?? \(binding.initializer?.value ?? "nil") }",
            AccessorDeclSyntax(accessorSpecifier: .keyword(.set)) { "_\(binding.pattern.trimmed) = newValue // \(raw: labels.reversed().joined())" },
        ]
    }
}

protocol BodyOrNothing {}

@main
struct DonorPlugin: CompilerPlugin {
    let providingMacros: [Macro.Type] = [Describe.self, Declare.self, Members.self, Around.self]
}
