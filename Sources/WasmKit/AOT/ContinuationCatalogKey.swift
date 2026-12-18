import WasmParser
import WasmTypes

/// Identity of a scalar body before linking. Calls are represented by an
/// ordinal and use separate typed dependency records, so their guest
/// function indices do not affect matching.
package struct ContinuationCatalogKey: Codable, Hashable {
    let parameters: [String]
    let results: [String]
    let locals: [String]
    let instructions: [UInt8]
    let entryOffset: Int

    static func describe(_ function: GuestFunction) throws -> (key: Self, callees: [FunctionIndex]) {
        struct CallCollector: AnyInstructionVisitor {
            typealias VisitorError = Never
            var binaryOffset = 0
            var callee: FunctionIndex?
            mutating func visit(_ instruction: WasmParser.Instruction) {
                if case .call(let index) = instruction { callee = index } else { callee = nil }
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
        var visitor = CallCollector()
        var instructions: [UInt8] = []
        var callees: [FunctionIndex] = []
        while let visit = try parser.parse() {
            visit(visitor: &visitor)
            if let callee = visitor.callee {
                instructions += [0x10, 0]
                callees.append(callee)
            } else {
                let start = expression.startIndex + visitor.binaryOffset - firstOffset
                let end = expression.startIndex + parser.offset - firstOffset
                instructions += expression[start..<end]
            }
        }
        return (
            Self(
                parameters: parameters, results: results, locals: locals, instructions: instructions,
                entryOffset: layout.entryOffset), callees
        )
    }
}

package struct ContinuationCatalogEntry: Codable {
    let key: ContinuationCatalogKey
    let calls: [Dependency]
    let symbol: String
    let usesMemory: Bool?

    package var identity: Identity { Identity(key: key, calls: calls) }

    package struct Identity: Hashable {
        let key: ContinuationCatalogKey
        let calls: [Dependency]
    }

    struct Dependency: Codable, Hashable {
        let parameters: [String]
        let results: [String]
        let entryOffset: Int
        let arguments: Int
        let typedBody: ContinuationCatalogKey?
    }
}
