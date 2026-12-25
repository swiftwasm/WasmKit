import WasmTypes

extension AbstractHeapType {
    /// The byte that encodes this heap type in the binary format.
    ///
    /// > Note:
    /// <https://webassembly.github.io/gc/core/binary/types.html#heap-types>
    package var binaryEncoding: UInt8 {
        switch self {
        case .funcRef: 0x70
        case .externRef: 0x6F
        case .exnRef: 0x69
        case .any: 0x6E
        case .eq: 0x6D
        case .i31: 0x6C
        case .structRef: 0x6B
        case .arrayRef: 0x6A
        case .noneRef: 0x71
        case .noExtern: 0x72
        case .noFunc: 0x73
        case .noExn: 0x74
        }
    }

    @usableFromInline
    package init?(binaryEncoding: UInt8) {
        switch binaryEncoding {
        case 0x70: self = .funcRef
        case 0x6F: self = .externRef
        case 0x69: self = .exnRef
        case 0x6E: self = .any
        case 0x6D: self = .eq
        case 0x6C: self = .i31
        case 0x6B: self = .structRef
        case 0x6A: self = .arrayRef
        case 0x71: self = .noneRef
        case 0x72: self = .noExtern
        case 0x73: self = .noFunc
        case 0x74: self = .noExn
        default: return nil
        }
    }
}

/// Function code in a module
/// > Note:
/// <https://webassembly.github.io/spec/core/binary/modules.html#binary-code>
public struct Code: Sendable {
    // A module can define tens of thousands of functions, most of which never
    // run, and every one of them has a `Code`. The fields are therefore packed:
    // the body is kept as its storage and 32-bit positions in it, not as a
    // `ByteSlice`, and the counts are 32 bits wide.

    /// The storage of ``body``.
    @usableFromInline
    internal let storage: ByteStorage?
    /// The index of the first byte of ``body`` in its storage.
    @usableFromInline
    internal let bodyStart: UInt32
    /// The number of bytes of ``body``.
    @usableFromInline
    internal let bodySize: UInt32
    /// The offset of ``body`` in the module, which the expression is parsed with.
    @usableFromInline
    internal let moduleOffset: UInt32
    /// The number of bytes the declarations of the locals take in ``body``.
    @usableFromInline
    internal let localDeclarationBytes: UInt32
    @usableFromInline
    internal let localCountStorage: UInt32
    @usableFromInline
    internal let vectorLocalCountStorage: UInt32
    /// The raw value of ``features``.
    @usableFromInline
    internal let featureBits: UInt32

    /// The body of the function as it is in the module: the declarations of its
    /// locals, then its expression.
    ///
    /// The declarations are checked when the code section is parsed, and
    /// expanded only when ``locals`` is asked for.
    @inlinable
    internal var body: ByteSlice {
        ByteSlice(
            storage: storage, base: storage?.base,
            startIndex: Int(bodyStart), endIndex: Int(bodyStart) + Int(bodySize))
    }
    @inlinable
    internal var localDeclarationSize: Int { Int(localDeclarationBytes) }
    /// The number of local variables in the function, without its parameters.
    @inlinable
    public var localCount: Int { Int(localCountStorage) }
    /// The number of local variables of type `v128`.
    @inlinable
    package var vectorLocalCount: Int { Int(vectorLocalCountStorage) }

    // Parser state used to parse the expression body lazily
    @inlinable
    internal var bodyOffset: Int { Int(moduleOffset) }
    @inlinable
    internal var features: WasmFeatureSet { WasmFeatureSet(rawValue: Int(featureBits)) }

    /// Local variables in the function
    public var locals: [ValueType] {
        Self.expandLocals(body: body, count: localCount, features: features)
    }

    /// Expression body of the function
    @inlinable
    public var expression: ByteSlice {
        body[(body.startIndex + localDeclarationSize)..<body.endIndex]
    }

    /// The number of bytes of ``expression``.
    @inlinable
    public var expressionSize: Int { Int(bodySize) - Int(localDeclarationBytes) }

    @inlinable
    internal var offset: Int { bodyOffset + localDeclarationSize }

    #if WasmDebuggingSupport
        package var originalAddress: Int { self.offset }

        /// Start of the function body (locals declaration). DWARF's `DW_AT_low_pc` typically
        /// points here.
        package var originalBodyAddress: Int { self.bodyOffset }
    #endif

    /// Reads the declarations of the locals at the start of `body`, which is at
    /// `bodyOffset` in the module, without expanding them.
    ///
    /// A body over the limit is still read to the end of its groups, so that a
    /// malformed group is reported first.
    @usableFromInline
    init(body: ByteSlice, bodyOffset: Int, features: WasmFeatureSet, maxLocals: UInt64) throws(WasmParserError) {
        var stream = ByteStream(ByteSliceSource(bytes: body))
        var totalLocals: UInt64 = 0
        var vectorLocals: UInt64 = 0
        do throws(WasmParserError) {
            let groupCount: UInt32 = try stream.parseUnsigned()
            for _ in 0..<groupCount {
                let n: UInt32 = try stream.parseUnsigned()
                let type = try stream.parseValueType(features: features)
                totalLocals += UInt64(n)
                if type == .v128 { vectorLocals += UInt64(n) }
            }
        } catch {
            // The stream counts from the start of the body.
            var error = error
            error.location = error.location.map { $0 + bodyOffset }
            throw error
        }
        guard totalLocals < maxLocals else {
            throw WasmParserError(message: .tooManyLocals(totalLocals, limit: maxLocals), offset: bodyOffset + stream.currentIndex)
        }
        // A section is at most 4 GiB, and so is the number of locals; a module
        // read from storage with larger indices than that is not supported.
        guard let bodyStart = UInt32(exactly: body.startIndex), let moduleOffset = UInt32(exactly: bodyOffset),
            let bodySize = UInt32(exactly: body.count), let localCount = UInt32(exactly: totalLocals),
            let featureBits = UInt32(exactly: features.rawValue)
        else {
            throw WasmParserError("function body out of the supported range of offsets", offset: bodyOffset)
        }
        self.storage = body.storage
        self.bodyStart = bodyStart
        self.bodySize = bodySize
        self.moduleOffset = moduleOffset
        self.localDeclarationBytes = UInt32(stream.currentIndex)
        self.localCountStorage = localCount
        self.vectorLocalCountStorage = UInt32(vectorLocals)
        self.featureBits = featureBits
    }

    /// Expands declarations that ``init(body:bodyOffset:features:maxLocals:)`` accepted.
    private static func expandLocals(body: ByteSlice, count: Int, features: WasmFeatureSet) -> [ValueType] {
        var locals: [ValueType] = []
        guard count > 0 else { return locals }
        locals.reserveCapacity(count)
        var stream = ByteStream(ByteSliceSource(bytes: body))
        do throws(WasmParserError) {
            let groupCount: UInt32 = try stream.parseUnsigned()
            for _ in 0..<groupCount {
                let n: UInt32 = try stream.parseUnsigned()
                let type = try stream.parseValueType(features: features)
                locals.append(contentsOf: repeatElement(type, count: Int(n)))
            }
        } catch {
            preconditionFailure("The declarations of the locals were checked when the code section was parsed")
        }
        return locals
    }
}

/// The bytes of a slice as a stream that counts from the start of the slice.
@usableFromInline
struct ByteSliceSource: ByteStreamSource {
    @usableFromInline let bytes: ByteSlice

    @inlinable
    init(bytes: ByteSlice) { self.bytes = bytes }

    @inline(__always)
    @inlinable
    func readByte(at offset: Int) throws(WasmParserError) -> UInt8? {
        let index = bytes.startIndex + offset
        guard index < bytes.endIndex else { return nil }
        return bytes.base.unsafelyUnwrapped[index]
    }

    @inlinable
    func readBytes(from startOffset: Int, to endOffset: Int) throws(WasmParserError) -> ByteSlice? {
        let upperIndex = bytes.startIndex + endOffset
        guard upperIndex <= bytes.endIndex else { return nil }
        return bytes[(bytes.startIndex + startOffset)..<upperIndex]
    }
}

extension Code: Equatable {
    public static func == (lhs: Code, rhs: Code) -> Bool {
        return lhs.locals == rhs.locals && lhs.expression == rhs.expression
    }
}

public struct MemArg: Equatable, Sendable {
    public let offset: UInt64
    public let align: UInt32
    /// The memory the instruction accesses; always 0 without the multi-memory proposal.
    public let memory: UInt32

    public init(offset: UInt64, align: UInt32, memory: UInt32 = 0) {
        self.offset = offset
        self.align = align
        self.memory = memory
    }
}

public enum BlockType: Equatable, Sendable {
    case empty
    case type(ValueType)
    case funcType(UInt32)
}

/// > Note:
/// <https://webassembly.github.io/spec/core/syntax/types.html#limits>
public struct Limits: Equatable, Sendable {
    public var min: UInt64
    public var max: UInt64?
    public var isMemory64: Bool
    public var shared: Bool

    public init(min: UInt64, max: UInt64? = nil, isMemory64: Bool = false, shared: Bool = false) {
        self.min = min
        self.max = max
        self.isMemory64 = isMemory64
        self.shared = shared
    }
}

/// > Note:
/// <https://webassembly.github.io/spec/core/syntax/types.html#memory-types>
public typealias MemoryType = Limits

/// > Note:
/// <https://webassembly.github.io/spec/core/syntax/types.html#table-types>
public struct TableType: Equatable, Sendable {
    public var elementType: ReferenceType
    public var limits: Limits

    public init(elementType: ReferenceType, limits: Limits) {
        self.elementType = elementType
        self.limits = limits
    }
}

/// > Note:
/// <https://webassembly.github.io/spec/core/syntax/types.html#global-types>
public enum Mutability: Equatable, Sendable {
    case constant
    case variable
}

/// > Note:
/// <https://webassembly.github.io/spec/core/syntax/types.html#global-types>
public struct GlobalType: Equatable, Sendable {
    public let mutability: Mutability
    public let valueType: ValueType

    public init(mutability: Mutability, valueType: ValueType) {
        self.mutability = mutability
        self.valueType = valueType
    }
}

/// > Note:
/// <https://webassembly.github.io/spec/core/syntax/types.html#external-types>
public enum ExternalType: Sendable {
    case function(FunctionType)
    case table(TableType)
    case memory(MemoryType)
    case global(GlobalType)
}

public enum IEEE754 {
    public struct Float32: Equatable, Sendable {
        public let bitPattern: UInt32

        public init(bitPattern: UInt32) {
            self.bitPattern = bitPattern
        }
    }
    public struct Float64: Equatable, Sendable {
        public let bitPattern: UInt64

        public init(bitPattern: UInt64) {
            self.bitPattern = bitPattern
        }
    }
}

public struct BrTable: Equatable, Sendable {
    public let labelIndices: [UInt32]
    public let defaultIndex: UInt32

    public init(labelIndices: [UInt32], defaultIndex: UInt32) {
        self.labelIndices = labelIndices
        self.defaultIndex = defaultIndex
    }
}

/// A custom section in a module
public struct CustomSection: Equatable, Sendable {
    public let name: String
    public let bytes: ByteSlice
}

/// > Note:
/// <https://webassembly.github.io/spec/core/syntax/modules.html#syntax-typeidx>

/// Index type for function types within a module
public typealias TypeIndex = UInt32
/// Index type for tables within a module
public typealias FunctionIndex = UInt32
/// Index type for tables within a module
public typealias TableIndex = UInt32
/// Index type for memories within a module
public typealias MemoryIndex = UInt32
/// Index type for globals within a module
public typealias GlobalIndex = UInt32
/// Index type for elements within a module
public typealias ElementIndex = UInt32
/// Index type for data segments within a module
public typealias DataIndex = UInt32
/// Index type for tags within a module
public typealias TagIndex = UInt32

/// The instructions of a constant expression, usually ending with `end`.
///
/// Most constant expressions, such as the offsets of data segments, are one
/// instruction and `end`. Those are kept inline rather than in an array.
public struct ConstExpression: RandomAccessCollection, Equatable, Sendable, ExpressibleByArrayLiteral,
    CustomStringConvertible
{
    @usableFromInline
    enum Storage: Equatable, Sendable {
        /// One instruction followed by `end`.
        case terminated(Instruction)
        case instructions([Instruction])
    }

    @usableFromInline let storage: Storage

    @inlinable
    public init(_ instructions: [Instruction]) {
        if instructions.count == 2, instructions[1] == .end {
            storage = .terminated(instructions[0])
        } else {
            storage = .instructions(instructions)
        }
    }

    /// An expression of one instruction followed by `end`.
    @inlinable
    public init(terminating instruction: Instruction) {
        storage = .terminated(instruction)
    }

    @inlinable
    public init(arrayLiteral elements: Instruction...) {
        self.init(elements)
    }

    @inlinable public var startIndex: Int { 0 }

    @inlinable public var endIndex: Int {
        switch storage {
        case .terminated: return 2
        case .instructions(let instructions): return instructions.count
        }
    }

    @inlinable
    public subscript(position: Int) -> Instruction {
        switch storage {
        case .terminated(let instruction):
            precondition(position == 0 || position == 1, "Index out of range")
            return position == 0 ? instruction : .end
        case .instructions(let instructions): return instructions[position]
        }
    }

    public var description: String { Array(self).description }
}

/// Table entry in a module
/// > Note:
/// <https://webassembly.github.io/spec/core/syntax/modules.html#tables>
public struct Table: Equatable, Sendable {
    public let type: TableType
    /// The value every element starts with, or `nil` for null. Only tables of
    /// the typed function references proposal have one.
    public let initializer: ConstExpression?

    public init(type: TableType, initializer: ConstExpression? = nil) {
        self.type = type
        self.initializer = initializer
    }
}

/// > Note:
/// <https://webassembly.github.io/spec/core/syntax/modules.html#memories>
public struct Memory: Equatable, Sendable {
    public let type: MemoryType
}

/// Global entry in a module
/// > Note:
/// <https://webassembly.github.io/spec/core/syntax/modules.html#globals>
public struct Global: Equatable, Sendable {
    public let type: GlobalType
    public let initializer: ConstExpression
}

/// Tag entry in a module
/// > Note:
/// <https://webassembly.github.io/exception-handling/core/syntax/modules.html#tags>
public struct Tag: Equatable, Sendable {
    /// The type index of the tag's function type (parameters = exception payload, results must be empty).
    public let type: TypeIndex

    public init(type: TypeIndex) {
        self.type = type
    }
}

/// Catch clause within a `try_table` instruction.
/// > Note:
/// <https://webassembly.github.io/exception-handling/core/binary/instructions.html#control-instructions>
public enum CatchClause: Equatable, Sendable {
    /// Catches an exception matching the given tag and branches with payload values.
    case `catch`(tagIndex: TagIndex, labelIndex: UInt32)
    /// Like `catch`, but also passes an `exnref`.
    case catchRef(tagIndex: TagIndex, labelIndex: UInt32)
    /// Catches any exception and branches with no extra values.
    case catchAll(labelIndex: UInt32)
    /// Like `catchAll`, but also passes an `exnref`.
    case catchAllRef(labelIndex: UInt32)
}

/// The catch clauses of a `try_table` instruction.
public struct TryCatch: Equatable, Sendable {
    public let catches: [CatchClause]

    public init(catches: [CatchClause]) {
        self.catches = catches
    }
}

/// Segment of elements that are initialized in a table
/// > Note:
/// <https://webassembly.github.io/spec/core/syntax/modules.html#element-segments>
public struct ElementSegment: Equatable, Sendable {
    @usableFromInline
    struct Flag: OptionSet, Sendable {
        @usableFromInline let rawValue: UInt32

        @inlinable
        init(rawValue: UInt32) {
            self.rawValue = rawValue
        }

        @inlinable var segmentHasElemKind: Bool {
            !contains(.usesExpressions) && rawValue != 0
        }

        @inlinable var segmentHasRefType: Bool {
            contains(.usesExpressions) && rawValue != 4
        }

        @usableFromInline static let isPassiveOrDeclarative = Flag(rawValue: 1 << 0)
        @usableFromInline static let isDeclarative = Flag(rawValue: 1 << 1)
        @usableFromInline static let hasTableIndex = Flag(rawValue: 1 << 1)
        @usableFromInline static let usesExpressions = Flag(rawValue: 1 << 2)
    }

    public enum Mode: Equatable, Sendable {
        case active(table: UInt32, offset: ConstExpression)
        case declarative
        case passive
    }

    /// How the items are stored. Most segments list functions by index, and
    /// keeping those as indices saves an array for each item.
    @usableFromInline
    enum Items: Equatable, Sendable {
        case functions([UInt32])
        case expressions([ConstExpression])
    }

    public let type: ReferenceType
    @usableFromInline let items: Items
    public let mode: Mode

    /// The items, each as a constant expression. An item given by function index is `[.refFunc]`, without `end`.
    public var initializer: [ConstExpression] {
        switch items {
        case .functions(let indices): return indices.map { [.refFunc(functionIndex: $0)] }
        case .expressions(let expressions): return expressions
        }
    }

    /// The function indices of a segment whose items are given by index rather than by expression.
    public var functionIndices: [UInt32]? {
        guard case .functions(let indices) = items else { return nil }
        return indices
    }

    public init(type: ReferenceType, initializer: [ConstExpression], mode: Mode) {
        self.type = type
        self.items = .expressions(initializer)
        self.mode = mode
    }

    @usableFromInline
    init(type: ReferenceType, functionIndices: [UInt32], mode: Mode) {
        self.type = type
        self.items = .functions(functionIndices)
        self.mode = mode
    }

    public static func == (lhs: ElementSegment, rhs: ElementSegment) -> Bool {
        guard lhs.type == rhs.type, lhs.mode == rhs.mode else { return false }
        if lhs.items == rhs.items { return true }
        return lhs.initializer == rhs.initializer
    }
}

/// Data segment in a module
/// > Note:
/// <https://webassembly.github.io/spec/core/syntax/modules.html#data-segments>
public enum DataSegment: Equatable, Sendable {
    public struct Active: Equatable, Sendable {
        public let index: UInt32
        public let offset: ConstExpression
        public let initializer: ByteSlice

        @inlinable init(index: UInt32, offset: ConstExpression, initializer: ByteSlice) {
            self.index = index
            self.offset = offset
            self.initializer = initializer
        }
    }

    case passive(ByteSlice)
    case active(Active)
}

/// Exported entity in a module
/// > Note:
/// <https://webassembly.github.io/spec/core/syntax/modules.html#exports>
public struct Export: Equatable, Sendable {
    /// Name of the export
    public let name: String
    /// Descriptor of the export
    public let descriptor: ExportDescriptor

    public init(name: String, descriptor: ExportDescriptor) {
        self.name = name
        self.descriptor = descriptor
    }
}

/// Export descriptor
public enum ExportDescriptor: Equatable, Sendable {
    /// Function export
    case function(FunctionIndex)
    /// Table export
    case table(TableIndex)
    /// Memory export
    case memory(MemoryIndex)
    /// Global export
    case global(GlobalIndex)
    /// Tag export
    case tag(TagIndex)
}

/// Import entity in a module
/// > Note:
/// <https://webassembly.github.io/spec/core/syntax/modules.html#imports>
public struct Import: Equatable, Sendable {
    /// Module name imported from
    public let module: String
    /// Name of the import
    public let name: String
    /// Descriptor of the import
    public let descriptor: ImportDescriptor

    public init(module: String, name: String, descriptor: ImportDescriptor) {
        self.module = module
        self.name = name
        self.descriptor = descriptor
    }
}

/// Import descriptor
public enum ImportDescriptor: Equatable, Sendable {
    /// Function import
    case function(TypeIndex)
    /// Table import
    case table(TableType)
    /// Memory import
    case memory(MemoryType)
    /// Global import
    case global(GlobalType)
    /// Tag import
    case tag(TypeIndex)
}

@usableFromInline
protocol RawUnsignedInteger: FixedWidthInteger & UnsignedInteger {
    associatedtype Signed: RawSignedInteger where Signed.Unsigned == Self
    init(bitPattern: Signed)
}

@usableFromInline
protocol RawSignedInteger: FixedWidthInteger & SignedInteger {
    associatedtype Unsigned: RawUnsignedInteger where Unsigned.Signed == Self
    init(bitPattern: Unsigned)
}

extension UInt8: RawUnsignedInteger {
    @usableFromInline typealias Signed = Int8
}

extension UInt16: RawUnsignedInteger {
    @usableFromInline typealias Signed = Int16
}

extension UInt32: RawUnsignedInteger {
    @usableFromInline typealias Signed = Int32
}

extension UInt64: RawUnsignedInteger {
    @usableFromInline typealias Signed = Int64
}

extension Int8: RawSignedInteger {}
extension Int16: RawSignedInteger {}
extension Int32: RawSignedInteger {}
extension Int64: RawSignedInteger {}

extension RawUnsignedInteger {
    var signed: Signed {
        .init(bitPattern: self)
    }
}

extension Instruction.Load {
    /// The type of the value loaded from memory
    @_alwaysEmitIntoClient
    public var type: ValueType {
        switch self {
        case .i32Load, .i32AtomicLoad: return .i32
        case .i64Load, .i64AtomicLoad: return .i64
        case .f32Load: return .f32
        case .f64Load: return .f64
        case .v128Load, .v128Load8X8S, .v128Load8X8U, .v128Load16X4S, .v128Load16X4U,
            .v128Load32X2S, .v128Load32X2U, .v128Load8Splat, .v128Load16Splat, .v128Load32Splat,
            .v128Load64Splat, .v128Load32Zero, .v128Load64Zero:
            return .v128
        case .i32Load8S: return .i32
        case .i32Load8U, .i32AtomicLoad8U: return .i32
        case .i32Load16S: return .i32
        case .i32Load16U, .i32AtomicLoad16U: return .i32
        case .i64Load8S: return .i64
        case .i64Load8U, .i64AtomicLoad8U: return .i64
        case .i64Load16S: return .i64
        case .i64Load16U, .i64AtomicLoad16U: return .i64
        case .i64Load32S: return .i64
        case .i64Load32U, .i64AtomicLoad32U: return .i64
        }
    }
}

extension Instruction.Store {
    /// The type of the value stored to memory
    @_alwaysEmitIntoClient
    public var type: ValueType {
        switch self {
        case .i32Store, .i32AtomicStore: return .i32
        case .i64Store, .i64AtomicStore: return .i64
        case .f32Store: return .f32
        case .f64Store: return .f64
        case .v128Store: return .v128
        case .i32Store8, .i32AtomicStore8: return .i32
        case .i32Store16, .i32AtomicStore16: return .i32
        case .i64Store8, .i64AtomicStore8: return .i64
        case .i64Store16, .i64AtomicStore16: return .i64
        case .i64Store32, .i64AtomicStore32: return .i64
        }
    }
}

extension Limits: CustomStringConvertible {
    public var description: String {
        var result = "min: \(min)"
        if let max = max { result += ", max: \(max)" }
        if shared { result += ", shared" }
        if isMemory64 { result += ", memory64" }
        return result
    }
}

extension TableType: CustomStringConvertible {
    public var description: String {
        "\(elementType) (\(limits))"
    }
}

extension Mutability: CustomStringConvertible {
    public var description: String {
        switch self {
        case .constant: return "const"
        case .variable: return "var"
        }
    }
}

extension GlobalType: CustomStringConvertible {
    public var description: String {
        "\(mutability) \(valueType)"
    }
}
