// Recognising a precompiled function in a module it was not generated from
//
// When a guest is edited and relinked, most of its functions -- the libraries it links, above
// all -- keep their code, but the linker moves things around them: function, global and type
// indices shift, and data lands at other addresses. What changes in such a body is exactly the
// immediates the linker filled in. So precompiled code does not bake those in. The generator
// treats each of them as a "hole" that native code reads from a per-instance link table, and a
// function is identified by its "shape": its body with the holes numbered instead of filled in.
// A function of any module with the same shape runs the same native code, with its own values
// in the link table.
//
// Which immediates are holes:
//
// - every index into the module: functions, globals, types, tables, data and element segments;
// - a constant or a memory offset the body encodes padded, that is, as a LEB128 longer than it
//   needs. wasm-ld writes every relocated value padded to a fixed width, so that relinking
//   changes no body's length, while compilers write their own constants minimally; padding is
//   how an address or a function-table slot shows itself without relocation sections. The same
//   value written minimally elsewhere in the body is a constant of the program that happens to be
//   equal, and stays a literal. Code generated with `--fixed-data-addresses` keeps these as
//   literals too, which is faster where code reaches much data at fixed addresses, at the price
//   of matching only where that data did not move.
//
// Holes are numbered by the first occurrence of each distinct value of each kind, so a body
// using one address twice has one hole, and matches only a body that also uses one address
// there twice.
//
// Nothing depends on the guess being right: what is a hole is read from the module being
// loaded, and what is not is part of the shape and must be equal. The facts native code relies
// on about the values themselves -- the type of a called function, of a global, and so on -- are
// the function's "linkage", checked separately; see `Module.aotLinkage(of:guardsMemory:)`.

import WasmParser

/// A value a precompiled function reads from the link table instead of having it as a literal.
@_spi(AOT)
public struct AOTHole: Hashable, Sendable {
    public enum Kind: UInt8, Sendable {
        /// A function index, of `call` or `ref.func`.
        case function
        case global
        /// A type index, of `call_indirect` or a block type.
        case type
        case table
        case data
        case element
        /// An `i32.const` operand the linker filled in.
        case i32
        /// An `i64.const` operand the linker filled in.
        case i64
        /// The static offset of a memory access the linker filled in.
        case offset
    }

    public let kind: Kind
    public let value: UInt64

    public init(kind: Kind, value: UInt64) {
        self.kind = kind
        self.value = value
    }
}

/// What identifies a function body across modules; see the comment at the top of this file.
@_spi(AOT)
public struct AOTFunctionShape: Sendable {
    /// A hash of the function's type and locals, of whether memory 0 is one native code
    /// accesses directly, and of the body with its holes numbered.
    public let key: UInt64
    /// The holes, in the order they are numbered.
    public let holes: [AOTHole]
    let numbers: [AOTHole: Int]
    /// The hole of the constant or offset of the instruction at each position (its byte offset
    /// from the start of the body's instructions) where the linker filled one in.
    let sites: [Int: Int]

    /// The number of `hole`, if the body has it. Only meaningful for an index; whether a
    /// constant or an offset is a hole depends on where it is, see `number(at:)`.
    public func number(of hole: AOTHole) -> Int? {
        numbers[hole]
    }

    /// The number of the hole of the constant or memory offset of the instruction at `position`
    /// (its byte offset from the start of the body's instructions), if the linker filled it in.
    public func number(at position: Int) -> Int? {
        sites[position]
    }
}

/// A 64-bit hash fed one word at a time. Not cryptographic, and stable across runs and
/// platforms, unlike `Hasher`: the generator computes it at build time and the runtime again at
/// load time.
struct AOTShapeHasher {
    private(set) var value: UInt64 = 0xcbf2_9ce4_8422_2325

    mutating func combine(_ word: UInt64) {
        value = (value ^ word) &* 0x0000_0100_0000_01b3
        value ^= value >> 29
    }

    mutating func combine(_ type: ValueType) {
        switch type {
        case .i32: combine(1)
        case .i64: combine(2)
        case .f32: combine(3)
        case .f64: combine(4)
        case .v128: combine(5)
        case .ref(let reference): combine(reference)
        }
    }

    mutating func combine(_ reference: ReferenceType) {
        combine(reference.isNullable ? 6 : 7)
        switch reference.heapType {
        case .abstract(let abstract): combine(UInt64(abstract.rawValue))
        case .concrete(let typeIndex): combine(0x100 | UInt64(typeIndex))
        }
    }

    mutating func combine(_ type: FunctionType) {
        combine(UInt64(type.parameters.count))
        for t in type.parameters { combine(t) }
        combine(UInt64(type.results.count))
        for t in type.results { combine(t) }
    }

    /// Feeds `bytes` preceded by their count, so that where one run ends is part of the hash.
    mutating func combine(bytes: ArraySlice<UInt8>) {
        combine(UInt64(bytes.count))
        var index = bytes.startIndex
        while index + 8 <= bytes.endIndex {
            var word: UInt64 = 0
            for i in 0..<8 { word |= UInt64(bytes[index + i]) << (8 * UInt64(i)) }
            combine(word)
            index += 8
        }
        var tail: UInt64 = 0
        var shift: UInt64 = 0
        while index < bytes.endIndex {
            tail |= UInt64(bytes[index]) << shift
            shift += 8
            index += 1
        }
        if shift > 0 { combine(tail) }
    }
}

extension Module {
    /// Whether memory 0 is one native code accesses directly: present, 32-bit and not shared.
    /// Native code is generated differently without one, so this is part of every shape.
    var aotMemoryKind: UInt64 {
        guard let memory = memoryTypes.first else { return 0 }
        return !memory.isMemory64 && !memory.shared ? 1 : 2
    }

    /// The shape of defined function `index` (imports included in the numbering).
    ///
    /// With `relocatesData` off, the constants and offsets a linker filled in are part of the
    /// shape rather than holes.
    @_spi(AOT)
    public func aotShape(ofFunction index: UInt32, relocatesData: Bool = true) throws -> AOTFunctionShape {
        let definedIndex = Int(index) - moduleImports.numberOfFunctions
        guard definedIndex >= 0, definedIndex < functions.count else {
            throw WasmKitError("function \(index) is not defined by the module")
        }
        let function = functions[definedIndex]
        return try Self.aotShape(
            of: function.code, type: function.type, memoryKind: aotMemoryKind, relocatesData: relocatesData)
    }

    static func aotShape(
        of code: Code, type: FunctionType, memoryKind: UInt64, relocatesData: Bool
    ) throws -> AOTFunctionShape {
        let bytes = code.expression
        var hasher = AOTShapeHasher()
        hasher.combine(memoryKind)
        hasher.combine(type)
        hasher.combine(UInt64(code.locals.count))
        for t in code.locals { hasher.combine(t) }

        var holes: [AOTHole] = []
        var numbers: [AOTHole: Int] = [:]
        var sites: [Int: Int] = [:]
        func hole(_ kind: AOTHole.Kind, _ value: UInt64, at range: Range<Int>? = nil) {
            let hole = AOTHole(kind: kind, value: value)
            let number: Int
            if let existing = numbers[hole] {
                number = existing
            } else {
                number = holes.count
                numbers[hole] = number
                holes.append(hole)
            }
            if let range { sites[range.lowerBound - bytes.startIndex] = number }
            hasher.combine(UInt64(number))
        }

        // Runs of instructions without holes are hashed as bytes; an instruction with holes as
        // its opcode, its other immediates and the numbers of its holes.
        var runStart = bytes.startIndex
        try forEachInstruction(of: code) { instruction, range in
            func begin() {
                hasher.combine(1)
                hasher.combine(bytes: bytes[runStart..<range.lowerBound])
                runStart = range.upperBound
                hasher.combine(2)
                hasher.combine(bytes: bytes[range.lowerBound..<(range.lowerBound + opcodeLength(bytes, range))])
            }
            switch instruction {
            case .call(let index), .returnCall(let index), .refFunc(let index):
                begin()
                hole(.function, UInt64(index))
            case .callIndirect(let typeIndex, let table), .returnCallIndirect(let typeIndex, let table):
                begin()
                hole(.type, UInt64(typeIndex))
                hole(.table, UInt64(table))
            case .block(.funcType(let typeIndex)), .loop(.funcType(let typeIndex)), .if(.funcType(let typeIndex)):
                begin()
                hole(.type, UInt64(typeIndex))
            case .globalGet(let index), .globalSet(let index):
                begin()
                hole(.global, UInt64(index))
            case .tableGet(let table), .tableSet(let table), .tableSize(let table), .tableGrow(let table),
                .tableFill(let table):
                begin()
                hole(.table, UInt64(table))
            case .tableCopy(let destination, let source):
                begin()
                hole(.table, UInt64(destination))
                hole(.table, UInt64(source))
            case .tableInit(let element, let table):
                begin()
                hole(.element, UInt64(element))
                hole(.table, UInt64(table))
            case .elemDrop(let element):
                begin()
                hole(.element, UInt64(element))
            case .memoryInit(let data), .dataDrop(let data):
                begin()
                hole(.data, UInt64(data))
            case .i32Const(let value):
                guard relocatesData, range.count - 1 > signedLEBLength(Int64(value)) else { return }
                begin()
                hole(.i32, UInt64(UInt32(bitPattern: value)), at: range)
            case .i64Const(let value):
                guard relocatesData, range.count - 1 > signedLEBLength(value) else { return }
                begin()
                hole(.i64, UInt64(bitPattern: value), at: range)
            case .load(_, let memarg), .store(_, let memarg):
                guard relocatesData, offsetIsPadded(bytes, range, memarg.offset) else { return }
                begin()
                hasher.combine(UInt64(memarg.align))
                hole(.offset, memarg.offset, at: range)
            case .simdMemLane(_, let memarg, let lane):
                guard relocatesData, offsetIsPadded(bytes, range, memarg.offset) else { return }
                begin()
                hasher.combine(UInt64(memarg.align))
                hole(.offset, memarg.offset, at: range)
                hasher.combine(UInt64(lane))
            default:
                break
            }
        }
        hasher.combine(1)
        hasher.combine(bytes: bytes[runStart..<bytes.endIndex])
        return AOTFunctionShape(key: hasher.value, holes: holes, numbers: numbers, sites: sites)
    }

    /// Calls `body` with each instruction of `code` and the indices of its bytes in
    /// `code.expression`.
    private static func forEachInstruction(
        of code: Code, _ body: (WasmParser.Instruction, Range<Int>) throws -> Void
    ) throws {
        var parser = ExpressionParser(code: code)
        let start = parser.offset
        let base = code.expression.startIndex
        while true {
            let from = parser.offset
            guard let visit = try parser.parse() else { break }
            try body(visit.instruction, (base + from - start)..<(base + parser.offset - start))
        }
    }

    /// The length of the opcode at the start of `range`, including the sub-opcode of a prefixed
    /// instruction.
    private static func opcodeLength(_ bytes: ArraySlice<UInt8>, _ range: Range<Int>) -> Int {
        switch bytes[range.lowerBound] {
        case 0xFC, 0xFD, 0xFE: return 1 + lebLength(bytes, at: range.lowerBound + 1)
        default: return 1
        }
    }

    /// Whether the memory argument of the access in `range` encodes `offset` padded.
    private static func offsetIsPadded(_ bytes: ArraySlice<UInt8>, _ range: Range<Int>, _ offset: UInt64) -> Bool {
        let align = range.lowerBound + opcodeLength(bytes, range)
        let offsetStart = align + lebLength(bytes, at: align)
        return lebLength(bytes, at: offsetStart) > unsignedLEBLength(offset)
    }

    /// The number of bytes of the LEB128 at `index`.
    private static func lebLength(_ bytes: ArraySlice<UInt8>, at index: Int) -> Int {
        var i = index
        while i < bytes.endIndex, bytes[i] & 0x80 != 0 { i += 1 }
        return i - index + 1
    }

    private static func unsignedLEBLength(_ value: UInt64) -> Int {
        max(1, (64 - value.leadingZeroBitCount + 6) / 7)
    }

    private static func signedLEBLength(_ value: Int64) -> Int {
        // The sign bit has to fit too.
        let significant = value < 0 ? 64 - (~value).leadingZeroBitCount : 64 - value.leadingZeroBitCount
        return max(1, (significant + 1 + 6) / 7)
    }
}

extension Module {
    /// A hash of what native code relies on about the values of `holes` in this module, or `nil`
    /// when one of them does not exist here.
    ///
    /// Two functions of the same shape whose holes have the same linkage can run the same native
    /// code: the called functions, globals, tables, types and segments are of the kinds it was
    /// generated for. With `guardsMemory`, whether each offset is small enough to leave to the
    /// guard pages is part of it, because the generator decided that from the value.
    @_spi(AOT)
    public func aotLinkage(of holes: [AOTHole], guardsMemory: Bool) -> UInt64? {
        let importedGlobals = imports.compactMap { entry -> GlobalType? in
            if case .global(let type) = entry.descriptor { return type }
            return nil
        }
        var hasher = AOTShapeHasher()
        for hole in holes {
            hasher.combine(UInt64(hole.kind.rawValue))
            guard let index = Int(exactly: hole.value) else { return nil }
            switch hole.kind {
            case .function:
                guard hole.value <= UInt32.max, let type = try? resolveFunctionType(UInt32(hole.value)) else { return nil }
                hasher.combine(type)
            case .global:
                let type: GlobalType
                if index < importedGlobals.count {
                    type = importedGlobals[index]
                } else if index - importedGlobals.count < globals.count {
                    type = globals[index - importedGlobals.count].type
                } else {
                    return nil
                }
                hasher.combine(type.valueType)
                hasher.combine(type.mutability == .variable ? 1 : 0)
            case .type:
                guard index < types.count else { return nil }
                hasher.combine(types[index])
            case .table:
                guard index < tableTypes.count else { return nil }
                hasher.combine(tableTypes[index].elementType)
                hasher.combine(tableTypes[index].limits.isMemory64 ? 1 : 0)
            case .data:
                // `memory.init` and `data.drop` are only valid with a data count section.
                guard index < data.count, dataCount != nil else { return nil }
            case .element:
                guard index < elements.count else { return nil }
                hasher.combine(elements[index].type)
            case .i32, .i64:
                break
            case .offset:
                if guardsMemory {
                    hasher.combine(AOTHole.offsetIsGuarded(hole.value) ? 1 : 0)
                }
            }
        }
        return hasher.value
    }
}

extension AOTHole {
    /// Whether an access at an offset the linker filled in is left to the guard pages, in code
    /// generated with `--guarded-memory`: the value must leave room for the widest access, so
    /// that the decision does not depend on which accesses use it.
    @_spi(AOT)
    public static func offsetIsGuarded(_ offset: UInt64) -> Bool {
        offset <= AOTGuardedMemory.offsetLimit - 16
    }
}
