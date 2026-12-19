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

    // A real frame always includes the saved function, PC and SP. Zero
    // identifies entries with a linked parameter/result base.
    var hasBoundLiterals: Bool { entryOffset == 0 }

    static func describe(
        _ function: GuestFunction, bindLiterals: Bool = false
    ) throws -> (key: Self, callees: [ContinuationCallTarget], globals: [UInt32], literals: [UInt64]) {
        struct DependencyCollector: AnyInstructionVisitor {
            typealias VisitorError = Never
            var binaryOffset = 0
            var callee: ContinuationCallTarget?
            var global: (index: UInt32, opcode: UInt8)?
            var literal: (value: UInt64, opcode: UInt8)?
            mutating func visit(_ instruction: WasmParser.Instruction) {
                callee = nil
                global = nil
                literal = nil
                switch instruction {
                case .call(let index): callee = .direct(index)
                case .callIndirect(let type, let table): callee = .indirect(type: type, table: table)
                case .globalGet(let index): global = (index, 0x23)
                case .globalSet(let index): global = (index, 0x24)
                case .i32Const(let value): literal = (UInt64(UInt32(bitPattern: value)), 0x41)
                case .i64Const(let value): literal = (UInt64(bitPattern: value), 0x42)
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
        var callees: [ContinuationCallTarget] = []
        var globals: [UInt32] = []
        var literals: [UInt64] = []
        while let visit = try parser.parse() {
            visit(visitor: &visitor)
            if let callee = visitor.callee {
                switch callee {
                case .direct: instructions += [0x10, 0]
                case .indirect: instructions += [0x11, 0, 0]
                }
                callees.append(callee)
            } else if let global = visitor.global {
                instructions += [global.opcode, 0]
                globals.append(global.index)
            } else if bindLiterals, let literal = visitor.literal {
                instructions += [literal.opcode, 0]
                literals.append(literal.value)
            } else {
                let start = expression.startIndex + visitor.binaryOffset - firstOffset
                let end = expression.startIndex + parser.offset - firstOffset
                instructions += expression[start..<end]
            }
        }
        return (
            Self(
                parameters: parameters, results: results, locals: locals, instructions: instructions,
                entryOffset: bindLiterals ? 0 : layout.entryOffset), callees, globals, literals
        )
    }
}

extension ContinuationCatalogKey {
    package static let compactEncoding = CodingUserInfoKey(rawValue: "wasmkit.catalog.compactEncoding")!

    // The index uses a stable bucket number. Entries still compare their
    // whole key before binding, so collisions only affect how much we decode.
    package var instructionHash: UInt64 {
        instructions.reduce(0xcbf2_9ce4_8422_2325) { ($0 ^ UInt64($1)) &* 0x100_0000_01b3 }
    }

    private enum CodingKeys: String, CodingKey {
        case parameters, results, locals, instructions, entryOffset
    }

    package init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        parameters = try fields.decode([String].self, forKey: .parameters)
        results = try fields.decode([String].self, forKey: .results)
        locals = try fields.decode([String].self, forKey: .locals)
        entryOffset = try fields.decode(Int.self, forKey: .entryOffset)
        if let hex = try? fields.decode(String.self, forKey: .instructions) {
            // Decode the compact representation without boxing each byte as
            // a separate JSON value. Existing catalogs still use the array.
            var bytes: [UInt8] = []
            bytes.reserveCapacity(hex.utf8.count / 2)
            var digits = hex.utf8.makeIterator()
            while let first = digits.next() {
                guard let second = digits.next(), let high = Self.nibble(first), let low = Self.nibble(second) else {
                    throw DecodingError.dataCorruptedError(forKey: .instructions, in: fields, debugDescription: "invalid instruction hexadecimal bytes")
                }
                bytes.append((high << 4) | low)
            }
            instructions = bytes
        } else {
            instructions = try fields.decode([UInt8].self, forKey: .instructions)
        }
    }

    package func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(parameters, forKey: .parameters)
        try fields.encode(results, forKey: .results)
        try fields.encode(locals, forKey: .locals)
        try fields.encode(entryOffset, forKey: .entryOffset)
        if encoder.userInfo[Self.compactEncoding] as? Bool == true {
            let alphabet = Array("0123456789abcdef".utf8)
            let hex = String(unsafeUninitializedCapacity: instructions.count * 2) { output in
                for (index, byte) in instructions.enumerated() {
                    output[index * 2] = alphabet[Int(byte >> 4)]
                    output[index * 2 + 1] = alphabet[Int(byte & 15)]
                }
                return instructions.count * 2
            }
            try fields.encode(hex, forKey: .instructions)
        } else {
            try fields.encode(instructions, forKey: .instructions)
        }
    }

    private static func nibble(_ digit: UInt8) -> UInt8? {
        switch digit {
        case 48...57: return digit - 48
        case 97...102: return digit - 87
        default: return nil
        }
    }
}

package struct ContinuationCatalogEntry: Codable {
    let key: ContinuationCatalogKey
    let calls: [Dependency]
    let symbol: String
    let usesMemory: Bool?
    let globals: [GlobalDependency]?
    let usesUnreachable: Bool?
    let usesIntegerTraps: Bool?
    let literalCount: Int?
    let initializesLocals: Bool?

    package var identity: Identity { Identity(key: key, calls: calls, globals: globals ?? []) }
    package var instructionHash: UInt64 { key.instructionHash }
    package var hasTypedCalls: Bool { calls.contains { $0.typedBody != nil } }

    package var originalBodySizes: ClosedRange<Int> {
        // A call or global index that occupies one byte in the key can
        // occupy up to five bytes in the guest.
        let count = key.instructions.count
        let tableIndices = calls.lazy.filter { $0.selector != nil }.count
        return count...(count + 4 * (calls.count + tableIndices + (globals?.count ?? 0)) + 9 * (literalCount ?? 0))
    }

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
        let selector: Int?
    }
}
