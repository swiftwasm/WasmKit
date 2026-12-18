import WasmParser
import WasmTypes

/// Identity of a scalar body before linking. Calls are represented by an
/// ordinal and use separate typed dependency records. Global accesses
/// similarly bind to typed target storage. Module-local indices do not affect
/// matching.
package struct ContinuationCatalogKey: Codable, Hashable {
    let parameters: [String]
    let results: [String]
    let locals: [String]
    let instructions: [UInt8]
    let entryOffset: Int

    static func describe(_ function: GuestFunction) throws -> (key: Self, callees: [FunctionIndex], globals: [UInt32]) {
        struct DependencyCollector: AnyInstructionVisitor {
            typealias VisitorError = Never
            var binaryOffset = 0
            var callee: FunctionIndex?
            var global: (index: UInt32, opcode: UInt8)?
            mutating func visit(_ instruction: WasmParser.Instruction) {
                callee = nil
                global = nil
                switch instruction {
                case .call(let index): callee = index
                case .globalGet(let index): global = (index, 0x23)
                case .globalSet(let index): global = (index, 0x24)
                default: break
                }
            }
        }

        let type = function.type
        let parameters = try type.parameters.map(CEmitter.cType)
        let results = try type.results.map(CEmitter.cType)
        let locals = try function.code.locals.map(CEmitter.cType)
        let expression = function.code.expression
        let layout = try StackLayout(type: type, locals: function.code.locals, codeSize: expression.count)
        var parser = ExpressionParser(code: function.code)
        let firstOffset = parser.offset
        var visitor = DependencyCollector()
        var instructions: [UInt8] = []
        var callees: [FunctionIndex] = []
        var globals: [UInt32] = []
        while let visit = try parser.parse() {
            visit(visitor: &visitor)
            if let callee = visitor.callee {
                instructions += [0x10, 0]
                callees.append(callee)
            } else if let global = visitor.global {
                instructions += [global.opcode, 0]
                globals.append(global.index)
            } else {
                let start = expression.startIndex + visitor.binaryOffset - firstOffset
                let end = expression.startIndex + parser.offset - firstOffset
                instructions += expression[start..<end]
            }
        }
        return (
            Self(
                parameters: parameters, results: results, locals: locals, instructions: instructions,
                entryOffset: layout.entryOffset), callees, globals
        )
    }
}

package struct ContinuationCatalogEntry: Codable {
    let key: ContinuationCatalogKey
    let calls: [Dependency]
    let symbol: String
    let usesMemory: Bool?
    let globals: [GlobalDependency]?

    package var identity: Identity { Identity(key: key, calls: calls, globals: globals ?? []) }

    struct GlobalDependency: Codable, Hashable {
        let type: String
        let mutable: Bool
    }

    package struct Identity: Hashable {
        let key: ContinuationCatalogKey
        let calls: [Dependency]
        let globals: [GlobalDependency]
    }

    struct Dependency: Codable, Hashable {
        let parameters: [String]
        let results: [String]
        let entryOffset: Int
        let arguments: Int
        let typedBody: ContinuationCatalogKey?
    }
}
