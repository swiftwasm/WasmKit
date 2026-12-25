import WasmTypes

/// A streaming parser for WebAssembly binary format.
///
/// The parser is designed to be used to incrementally parse a WebAssembly binary bytestream.
public struct Parser<Source: ByteStreamSource> {
    @usableFromInline
    var stream: ByteStream<Source>
    @usableFromInline let limits: ParsingLimits
    @usableFromInline var orderTracking = OrderTracking()

    @usableFromInline
    enum NextParseTarget {
        case header
        case section
    }
    @usableFromInline
    var nextParseTarget: NextParseTarget

    public let features: WasmFeatureSet
    public var offset: Int {
        return stream.currentIndex
    }

    public init(stream: Source, features: WasmFeatureSet = .default) {
        self.stream = ByteStream(stream)
        self.features = features
        self.nextParseTarget = .header
        self.limits = .default
    }

    @usableFromInline
    internal func makeError(_ message: WasmParserError.Message) -> WasmParserError {
        return stream.makeError(message)
    }
}

extension ByteStream {
    @usableFromInline
    internal func makeError(_ message: WasmParserError.Message) -> WasmParserError {
        return WasmParserError(message: message, offset: currentIndex)
    }
}

extension Parser where Source == StaticByteStreamSource {

    /// Initialize a new parser with the given bytes
    ///
    /// - Parameters:
    ///   - bytes: The bytes of the WebAssembly binary file to parse
    ///   - features: Enabled WebAssembly features for parsing
    public init(bytes: [UInt8], features: WasmFeatureSet = .default) {
        self.init(stream: StaticByteStreamSource(bytes: bytes), features: features)
    }

    /// Initialize a new parser with the given bytes
    ///
    /// - Parameters:
    ///   - bytes: The bytes of the WebAssembly binary file to parse
    ///   - features: Enabled WebAssembly features for parsing
    public init(bytes: ArraySlice<UInt8>, features: WasmFeatureSet = .default) {
        self.init(stream: StaticByteStreamSource(bytes: bytes), features: features)
    }

    /// Initialize a new parser with the given bytes
    ///
    /// - Parameters:
    ///   - bytes: The bytes of the WebAssembly binary file to parse, such as a
    ///     file mapped with ``ByteSlice/init(mappingFileAt:)``
    ///   - features: Enabled WebAssembly features for parsing
    public init(bytes: ByteSlice, features: WasmFeatureSet = .default) {
        self.init(stream: StaticByteStreamSource(bytes: bytes), features: features)
    }
}

@_documentation(visibility: internal)
public struct ExpressionParser {
    /// The byte offset of the code in the module
    let codeOffset: Int
    /// The initial byte offset of the code buffer stream
    /// NOTE: This might be different from `codeOffset` if the code buffer
    /// is not a part of the initial `FileHandleStream` buffer
    let initialStreamOffset: Int
    @usableFromInline
    var parser: Parser<StaticByteStreamSource>

    /// Whether the final `end` opcode has been returned. We track this explicitly
    /// rather than checking `hasReachedEnd()` upfront because an exhausted stream
    /// without a preceding `end` opcode is a validation error, not a normal exit.
    @usableFromInline
    var reachedEnd: Bool

    public var offset: Int {
        self.codeOffset + self.parser.offset - self.initialStreamOffset
    }

    public init(code: Code) {
        self.parser = Parser(
            stream: StaticByteStreamSource(bytes: code.expression),
            features: code.features
        )
        self.codeOffset = code.offset
        self.initialStreamOffset = self.parser.offset
        self.reachedEnd = false
    }

    /// Parse the next instruction. Returns nil when expression is complete (end opcode reached at top level).
    @inlinable
    public mutating func parse() throws(WasmParserError) -> Visit? {
        if reachedEnd { return nil }
        let instructionOffset = offset
        let instruction = try parser.parseInstruction()
        if case .end = instruction, try parser.stream.hasReachedEnd() {
            reachedEnd = true
        }
        return Visit(instruction: instruction, offset: instructionOffset)
    }

    /// Parses the next instruction and passes it to `visitor`, without building an
    /// ``Instruction`` in between.
    ///
    /// - Parameter makeError: converts a parser error to the visitor's error.
    /// - Returns: `false` when the expression is complete and nothing was visited.
    @inlinable
    public mutating func visitNext<V: InstructionVisitor & ~Copyable>(
        _ visitor: inout V, makeError: (WasmParserError) -> V.VisitorError
    ) throws(V.VisitorError) -> Bool {
        if reachedEnd { return false }
        visitor.binaryOffset = offset
        do {
            try parser.checkOpcodeIsEnabled()
        } catch {
            throw makeError(error)
        }
        let isEnd = try visitBinaryInstruction(decoder: &parser, visitor: &visitor, makeError: makeError)
        if isEnd {
            do {
                reachedEnd = try parser.stream.hasReachedEnd()
            } catch {
                throw makeError(error)
            }
        }
        return true
    }

    /// A parsed instruction ready to be dispatched to a visitor.
    public struct Visit {
        @usableFromInline
        let instruction: Instruction
        @usableFromInline
        let offset: Int

        @usableFromInline
        init(instruction: Instruction, offset: Int) {
            self.instruction = instruction
            self.offset = offset
        }

        /// The parsed instruction, for a client that inspects it rather than
        /// dispatching it to a visitor.
        @inlinable
        public var parsedInstruction: Instruction { instruction }

        /// The offset of the instruction in the binary.
        @inlinable
        public var binaryOffset: Int { offset }

        @inlinable
        public func callAsFunction<V: InstructionVisitor & ~Copyable>(
            visitor: inout V
        ) throws(V.VisitorError) {
            visitor.binaryOffset = offset
            try dispatchInstruction(instruction, to: &visitor)
        }
    }
}

let WASM_MAGIC: [UInt8] = [0x00, 0x61, 0x73, 0x6D]

/// Flags for enabling/disabling WebAssembly features
public struct WasmFeatureSet: OptionSet, Sendable {
    /// The raw value of the feature set
    public let rawValue: Int

    /// Initialize a new feature set with the given raw value
    public init(rawValue: Int) {
        self.rawValue = rawValue
    }

    /// An individual WebAssembly proposal that a feature set can enable.
    ///
    /// This is the single source of truth for the proposals WasmKit knows
    /// about: the flags below and ``WasmFeatureSet/all`` are derived from it,
    /// and clients that present the proposals to users can enumerate them
    /// without repeating the list.
    public enum Feature: CaseIterable, Sendable {
        /// The WebAssembly memory64 proposal
        case memory64
        /// The WebAssembly reference types proposal
        case referenceTypes
        /// The WebAssembly threads proposal
        case threads
        /// The WebAssembly tail-call proposal
        case tailCall
        /// The WebAssembly SIMD proposal
        case simd
        /// The WebAssembly exception handling proposal
        case exceptionHandling
        /// The WebAssembly typed function references proposal
        case functionReferences
        /// The WebAssembly multi-memory proposal
        case multiMemory
        /// The WebAssembly garbage collection proposal
        case gc
        /// The WebAssembly wide arithmetic proposal
        case wideArithmetic

        // Reserved for the package-only Component Model async feature.
        @usableFromInline
        static let componentModelAsyncBit = 10

        /// The bit this proposal occupies in a feature set. The values are part
        /// of the stored representation, so they must stay stable.
        @usableFromInline
        var bit: Int {
            switch self {
            case .memory64: 0
            case .referenceTypes: 1
            case .threads: 2
            case .tailCall: 3
            case .simd: 4
            case .exceptionHandling: 5
            case .functionReferences: 6
            case .multiMemory: 7
            case .gc: 8
            case .wideArithmetic: 9
            }
        }
    }

    /// Initialize a feature set enabling exactly one proposal
    @_alwaysEmitIntoClient
    public init(_ feature: Feature) {
        self.init(rawValue: 1 << feature.bit)
    }

    /// The WebAssembly memory64 proposal
    @_alwaysEmitIntoClient
    public static var memory64: WasmFeatureSet { WasmFeatureSet(.memory64) }
    /// The WebAssembly reference types proposal
    @_alwaysEmitIntoClient
    public static var referenceTypes: WasmFeatureSet { WasmFeatureSet(.referenceTypes) }
    /// The WebAssembly threads proposal
    @_alwaysEmitIntoClient
    public static var threads: WasmFeatureSet { WasmFeatureSet(.threads) }
    /// The WebAssembly tail-call proposal
    @_alwaysEmitIntoClient
    public static var tailCall: WasmFeatureSet { WasmFeatureSet(.tailCall) }
    /// The WebAssembly SIMD proposal
    @_alwaysEmitIntoClient
    public static var simd: WasmFeatureSet { WasmFeatureSet(.simd) }
    /// The WebAssembly exception handling proposal
    @_alwaysEmitIntoClient
    public static var exceptionHandling: WasmFeatureSet { WasmFeatureSet(.exceptionHandling) }
    /// The WebAssembly typed function references proposal
    @_alwaysEmitIntoClient
    public static var functionReferences: WasmFeatureSet { WasmFeatureSet(.functionReferences) }
    /// The WebAssembly multi-memory proposal
    @_alwaysEmitIntoClient
    public static var multiMemory: WasmFeatureSet { WasmFeatureSet(.multiMemory) }
    /// The WebAssembly garbage collection proposal
    @_alwaysEmitIntoClient
    public static var gc: WasmFeatureSet { WasmFeatureSet(.gc) }
    /// The WebAssembly wide arithmetic proposal
    @_alwaysEmitIntoClient
    public static var wideArithmetic: WasmFeatureSet { WasmFeatureSet(.wideArithmetic) }
    /// The Component Model async proposal: `stream` and `future` types, `func async`, and the
    /// async canon built-ins. ``all`` does not include it.
    @_alwaysEmitIntoClient
    package static var componentModelAsync: WasmFeatureSet { WasmFeatureSet(rawValue: 1 << Feature.componentModelAsyncBit) }

    /// The default feature set
    public static let `default`: WasmFeatureSet = [.referenceTypes, .exceptionHandling]
    /// The feature set with all features enabled
    public static let all: WasmFeatureSet = Feature.allCases.reduce(into: WasmFeatureSet()) { $0.insert(WasmFeatureSet($1)) }
}

/// > Note:
/// <https://webassembly.github.io/spec/core/binary/conventions.html#vectors>
extension ByteStream {
    @inlinable
    mutating func parseVector<Content>(content parser: (inout Self) throws(WasmParserError) -> Content) throws(WasmParserError) -> [Content] {
        var contents = [Content]()
        let count: UInt32 = try parseUnsigned()
        for _ in 0..<count {
            try contents.append(parser(&self))
        }
        return contents
    }
}

/// > Note:
/// <https://webassembly.github.io/spec/core/binary/values.html#integers>
extension ByteStream {
    @inlinable
    mutating func parseUnsigned<T: RawUnsignedInteger>(_: T.Type = T.self) throws(WasmParserError) -> T {
        try decodeLEB128(stream: &self)
    }

    @inlinable
    mutating func parseSigned<T: FixedWidthInteger & RawSignedInteger>() throws(WasmParserError) -> T {
        try decodeLEB128(stream: &self)
    }

    @usableFromInline
    mutating func parseVarSigned33() throws(WasmParserError) -> Int64 {
        try decodeLEB128(stream: &self, bitWidth: 33)
    }
}

/// > Note:
/// <https://webassembly.github.io/spec/core/binary/values.html#names>
extension ByteStream {
    package mutating func parseName() throws(WasmParserError) -> String {
        let bytes = try parseVector { (s) throws(WasmParserError) -> UInt8 in
            try s.consumeAny()
        }

        // TODO(optimize): Utilize ASCII fast path in UTF8 decoder
        var name = ""

        var iterator = bytes.makeIterator()
        var decoder = UTF8()
        Decode: while true {
            switch decoder.decode(&iterator) {
            case .scalarValue(let scalar): name.append(Character(scalar))
            case .emptyInput: break Decode
            case .error: throw WasmParserError(message: .invalidUTF8(bytes), offset: currentIndex)
            }
        }

        return name
    }
}

extension Parser {
    @inlinable
    mutating func parseVector<Content>(content parser: (inout ByteStream<Source>) throws(WasmParserError) -> Content) throws(WasmParserError) -> [Content] {
        try stream.parseVector(content: parser)
    }

    @inline(__always)
    @inlinable
    mutating func parseUnsigned<T: RawUnsignedInteger>(_: T.Type = T.self) throws(WasmParserError) -> T {
        try stream.parseUnsigned(T.self)
    }

    @inlinable
    mutating func parseInteger<T: RawUnsignedInteger>() throws(WasmParserError) -> T {
        let signed: T.Signed = try stream.parseSigned()
        return T(bitPattern: signed)
    }

    mutating func parseName() throws(WasmParserError) -> String {
        try stream.parseName()
    }
}

/// > Note:
/// <https://webassembly.github.io/spec/core/binary/values.html#floating-point>
extension Parser {
    @usableFromInline
    mutating func parseFloat() throws(WasmParserError) -> UInt32 {
        let consumedLittleEndian = try stream.consume(count: 4).reversed()
        let bitPattern = consumedLittleEndian.reduce(UInt32(0)) { acc, byte in
            acc << 8 + UInt32(byte)
        }
        return bitPattern
    }

    @usableFromInline
    mutating func parseDouble() throws(WasmParserError) -> UInt64 {
        let consumedLittleEndian = try stream.consume(count: 8).reversed()
        let bitPattern = consumedLittleEndian.reduce(UInt64(0)) { acc, byte in
            acc << 8 + UInt64(byte)
        }
        return bitPattern
    }
}

/// Parse operations that only mutate the byte stream. They live on `ByteStream`
/// (rather than `Parser`) so the closure-taking vector parsers can invoke them on
/// the `inout ByteStream` handed to the closure, avoiding overlapping exclusive
/// access to `Parser`. WebAssembly feature flags — which some of these consult —
/// are threaded in explicitly rather than stored on the stream, keeping
/// `ByteStream` a format-agnostic cursor.
///
/// > Note:
/// <https://webassembly.github.io/spec/core/binary/types.html#types>
extension ByteStream {
    /// > Note:
    /// <https://webassembly.github.io/spec/core/binary/types.html#value-types>
    @usableFromInline
    mutating func parseValueType(features: WasmFeatureSet) throws(WasmParserError) -> ValueType {
        let b = try consumeAny()

        switch b {
        case 0x7F: return .i32
        case 0x7E: return .i64
        case 0x7D: return .f32
        case 0x7C: return .f64
        case 0x7B: return .v128
        default:
            guard let refType = try parseReferenceType(byte: b, features: features) else {
                throw makeError(.malformedValueType(b))
            }
            return .ref(refType)
        }
    }

    /// - Returns: `nil` if the given `byte` discriminator is malformed
    /// > Note:
    /// <https://webassembly.github.io/function-references/core/binary/types.html#reference-types>
    @usableFromInline
    mutating func parseReferenceType(byte: UInt8, features: WasmFeatureSet) throws(WasmParserError) -> ReferenceType? {
        switch byte {
        case 0x63:
            let heapType = try parseHeapType(features: features)
            // Without typed function references or GC, `0x63` only spells out a
            // nullable abstract type such as `funcref`.
            if case .concrete = heapType, !features.contains(.functionReferences), !features.contains(.gc) { return nil }
            return ReferenceType(isNullable: true, heapType: heapType)
        case 0x64:
            if features.contains(.functionReferences) {
                return try ReferenceType(isNullable: false, heapType: parseHeapType(features: features))
            }
            guard features.contains(.gc) else { return nil }
            let heapType = try parseHeapType(features: features)
            switch heapType {
            // As in wasm-tools, a non-nullable func or extern needs typed function references even with GC.
            case .abstract(.funcRef), .abstract(.externRef): return nil
            case .abstract(.exnRef) where !features.contains(.exceptionHandling): return nil
            default: return ReferenceType(isNullable: false, heapType: heapType)
            }
        case 0x69:
            guard features.contains(.exceptionHandling) else { return nil }
            return .exnRef
        case 0x74:
            // `noexn` is part of exception handling, but WasmKit runs none of the bottom heap types
            // yet, so it also needs the opt-in GC feature, unlike in wasm-tools.
            guard features.contains(.exceptionHandling), features.contains(.gc) else { return nil }
            return ReferenceType(isNullable: true, heapType: .abstract(.noExn))
        case 0x6A...0x6E, 0x71...0x73:
            guard features.contains(.gc), let heapType = AbstractHeapType(binaryEncoding: byte) else { return nil }
            return ReferenceType(isNullable: true, heapType: .abstract(heapType))
        case 0x6F: return .externRef
        case 0x70: return .funcRef
        default: return nil  // invalid discriminator
        }
    }

    /// > Note:
    /// <https://webassembly.github.io/function-references/core/binary/types.html#heap-types>
    @usableFromInline
    mutating func parseHeapType(features: WasmFeatureSet) throws(WasmParserError) -> HeapType {
        let b = try peek()
        switch b {
        case 0x69:
            _ = try consumeAny()
            return .exnRef
        case 0x6F:
            _ = try consumeAny()
            return .externRef
        case 0x70:
            _ = try consumeAny()
            return .funcRef
        case 0x74 where features.contains(.exceptionHandling) && features.contains(.gc),
            .some(0x6A...0x6E) where features.contains(.gc),
            .some(0x71...0x73) where features.contains(.gc):
            if let b, let heapType = AbstractHeapType(binaryEncoding: b) {
                _ = try consumeAny()
                return .abstract(heapType)
            }
        default:
            break
        }
        let rawIndex = try parseVarSigned33()
        guard let index = TypeIndex(exactly: rawIndex) else {
            throw makeError(.invalidFunctionType(rawIndex))
        }
        return .concrete(typeIndex: index)
    }

    /// > Note:
    /// <https://webassembly.github.io/spec/core/binary/types.html#function-types>
    @inlinable
    mutating func parseFunctionType(features: WasmFeatureSet) throws(WasmParserError) -> FunctionType {
        let opcode = try consumeAny()

        // XXX: spectest expects the first byte should be parsed as a LEB128 with 1 byte limit
        // but the spec itself doesn't require it, so just check the continue bit of LEB128 here.
        guard opcode & 0b10000000 == 0 else {
            throw makeError(.integerRepresentationTooLong)
        }
        guard opcode == 0x60 else {
            throw makeError(.malformedFunctionType(opcode))
        }
        return try parseFunctionTypeBody(features: features)
    }

    @inlinable
    mutating func parseFunctionTypeBody(features: WasmFeatureSet) throws(WasmParserError) -> FunctionType {
        let parameters = try parseVector { (s) throws(WasmParserError) in try s.parseValueType(features: features) }
        let results = try parseVector { (s) throws(WasmParserError) in try s.parseValueType(features: features) }
        return FunctionType(parameters: parameters, results: results)
    }

    /// > Note:
    /// <https://webassembly.github.io/gc/core/binary/types.html#recursive-types>
    @usableFromInline
    mutating func parseRecursiveGroup(features: WasmFeatureSet) throws(WasmParserError) -> RecursiveGroup {
        switch try peek() {
        case 0x4E:
            _ = try consumeAny()
            let types = try parseVector { (s) throws(WasmParserError) in try s.parseSubType(features: features) }
            return RecursiveGroup(types: types)
        default:
            return RecursiveGroup(types: [try parseSubType(features: features)])
        }
    }

    @usableFromInline
    mutating func parseSubType(features: WasmFeatureSet) throws(WasmParserError) -> SubType {
        switch try peek() {
        case 0x50, 0x4F:
            let isFinal = try consumeAny() == 0x4F
            let supertypes = try parseVector { (s) throws(WasmParserError) -> UInt32 in try s.parseUnsigned() }
            return SubType(isFinal: isFinal, supertypes: supertypes, body: try parseCompositeType(features: features))
        default:
            return SubType(isFinal: true, supertypes: [], body: try parseCompositeType(features: features))
        }
    }

    /// > Note:
    /// <https://webassembly.github.io/gc/core/binary/types.html#composite-types>
    @usableFromInline
    mutating func parseCompositeType(features: WasmFeatureSet) throws(WasmParserError) -> CompositeType {
        let opcode = try consumeAny()
        guard opcode & 0b10000000 == 0 else {
            throw makeError(.integerRepresentationTooLong)
        }
        switch opcode {
        case 0x60:
            return .function(try parseFunctionTypeBody(features: features))
        case 0x5F:
            let fields = try parseVector { (s) throws(WasmParserError) in try s.parseFieldType(features: features) }
            return .structType(StructType(fields: fields))
        case 0x5E:
            return .arrayType(ArrayType(element: try parseFieldType(features: features)))
        default:
            throw makeError(.malformedCompositeType(opcode))
        }
    }

    @usableFromInline
    mutating func parseFieldType(features: WasmFeatureSet) throws(WasmParserError) -> FieldType {
        let storage = try parseStorageType(features: features)
        return FieldType(storage: storage, isMutable: try parseMutability() == .variable)
    }

    @usableFromInline
    mutating func parseStorageType(features: WasmFeatureSet) throws(WasmParserError) -> StorageType {
        switch try peek() {
        case 0x78:
            _ = try consumeAny()
            return .packed(.i8)
        case 0x77:
            _ = try consumeAny()
            return .packed(.i16)
        default:
            return .value(try parseValueType(features: features))
        }
    }

    /// > Note:
    /// <https://webassembly.github.io/spec/core/binary/types.html#limits>
    @usableFromInline
    mutating func parseLimits(features: WasmFeatureSet) throws(WasmParserError) -> Limits {
        let b = try consumeAny()
        let sharedMask: UInt8 = 0b0010
        let isMemory64Mask: UInt8 = 0b0100

        let hasMax = b & 0b0001 != 0
        let shared = b & sharedMask != 0
        let isMemory64 = b & isMemory64Mask != 0

        var flagMask: UInt8 = 0b0001
        if features.contains(.threads) {
            flagMask |= sharedMask
        }
        if features.contains(.memory64) {
            flagMask |= isMemory64Mask
        }
        guard (b & ~flagMask) == 0 else {
            throw makeError(.malformedLimit(b))
        }

        let min: UInt64
        if isMemory64 {
            min = try parseUnsigned(UInt64.self)
        } else {
            min = try UInt64(parseUnsigned(UInt32.self))
        }
        var max: UInt64?
        if hasMax {
            if isMemory64 {
                max = try parseUnsigned(UInt64.self)
            } else {
                max = try UInt64(parseUnsigned(UInt32.self))
            }
        }
        return Limits(min: min, max: max, isMemory64: isMemory64, shared: shared)
    }

    /// > Note:
    /// <https://webassembly.github.io/spec/core/binary/types.html#memory-types>
    mutating func parseMemoryType(features: WasmFeatureSet) throws(WasmParserError) -> MemoryType {
        return try parseLimits(features: features)
    }

    /// > Note:
    /// <https://webassembly.github.io/spec/core/binary/types.html#table-types>
    @inlinable
    mutating func parseTableType(features: WasmFeatureSet) throws(WasmParserError) -> TableType {
        let b = try consumeAny()
        guard let elementType = try parseReferenceType(byte: b, features: features) else {
            throw WasmParserError(
                kind: .parserUnexpectedByte(b, expected: [0x6F, 0x70]),
                offset: currentIndex
            )
        }

        let limits = try parseLimits(features: features)
        return TableType(elementType: elementType, limits: limits)
    }

    /// > Note:
    /// <https://webassembly.github.io/spec/core/binary/types.html#global-types>
    @inlinable
    mutating func parseGlobalType(features: WasmFeatureSet) throws(WasmParserError) -> GlobalType {
        let valueType = try parseValueType(features: features)
        let mutability = try parseMutability()
        return GlobalType(mutability: mutability, valueType: valueType)
    }

    @inlinable
    mutating func parseMutability() throws(WasmParserError) -> Mutability {
        let b = try consumeAny()
        switch b {
        case 0x00:
            return .constant
        case 0x01:
            return .variable
        default:
            throw makeError(.malformedMutability(b))
        }
    }

    @inlinable mutating func parseVectorBytes() throws(WasmParserError) -> ByteSlice {
        let count: UInt32 = try parseUnsigned()
        return try consume(count: Int(count))
    }

    /// > Note:
    /// <https://webassembly.github.io/spec/core/binary/modules.html#binary-importdesc>
    mutating func parseImportDescriptor(features: WasmFeatureSet) throws(WasmParserError) -> ImportDescriptor {
        let descriptorOffset = currentIndex
        let b = try consumeAny()
        switch b {
        case 0x00: return try .function(parseUnsigned())
        case 0x01: return try .table(parseTableType(features: features))
        case 0x02: return try .memory(parseMemoryType(features: features))
        case 0x03: return try .global(parseGlobalType(features: features))
        case 0x04 where features.contains(.exceptionHandling):
            let attribute: UInt8 = try parseUnsigned()
            guard attribute == 0 else { throw makeError(.invalidTagAttribute(attribute)) }
            return try .tag(parseUnsigned())
        default:
            throw WasmParserError(kind: .parserUnexpectedByte(b, expected: nil), offset: descriptorOffset)
        }
    }

    /// > Note:
    /// <https://webassembly.github.io/spec/core/binary/modules.html#binary-exportdesc>
    mutating func parseExportDescriptor(features: WasmFeatureSet) throws(WasmParserError) -> ExportDescriptor {
        let descriptorOffset = currentIndex
        let b = try consumeAny()
        switch b {
        case 0x00: return try .function(parseUnsigned())
        case 0x01: return try .table(parseUnsigned())
        case 0x02: return try .memory(parseUnsigned())
        case 0x03: return try .global(parseUnsigned())
        case 0x04 where features.contains(.exceptionHandling): return try .tag(parseUnsigned())
        default:
            throw WasmParserError(kind: .parserUnexpectedByte(b, expected: nil), offset: descriptorOffset)
        }
    }
}

/// > Note:
/// <https://webassembly.github.io/spec/core/binary/types.html#types>
extension Parser {
    /// > Note:
    /// <https://webassembly.github.io/spec/core/binary/types.html#result-types>
    @inlinable
    mutating func parseResultType() throws(WasmParserError) -> BlockType {
        guard let nextByte = try stream.peek() else {
            throw makeError(.unexpectedEnd)
        }
        switch nextByte {
        case 0x40:
            _ = try stream.consumeAny()
            return .empty
        case 0x7B...0x7F, 0x70, 0x6F, 0x69, 0x63, 0x64,
            0x6A...0x6E where features.contains(.gc),
            0x71...0x73 where features.contains(.gc),
            0x74 where features.contains(.exceptionHandling) && features.contains(.gc):
            return try .type(stream.parseValueType(features: features))
        default:
            let rawIndex = try stream.parseVarSigned33()
            guard let index = TypeIndex(exactly: rawIndex) else {
                throw makeError(.invalidFunctionType(rawIndex))
            }
            return .funcType(index)
        }
    }

    /// > Note:
    /// <https://webassembly.github.io/spec/core/binary/instructions.html#memory-instructions>
    @inlinable
    mutating func parseMemarg() throws(WasmParserError) -> MemArg {
        var flags: UInt32 = try parseUnsigned()
        var memory: UInt32 = 0
        // With multi-memory, bit 6 of the flags says a memory index follows them.
        if features.contains(.multiMemory), flags & 0x40 != 0 {
            guard flags < 0x80 else {
                throw makeError(.malformedMemArgFlags(flags))
            }
            flags &= ~0x40
            memory = try parseUnsigned()
        }
        let offset: UInt64 = try features.contains(.memory64) ? parseUnsigned(UInt64.self) : UInt64(parseUnsigned(UInt32.self))
        return MemArg(offset: offset, align: flags, memory: memory)
    }
}

/// > Note:
/// <https://webassembly.github.io/spec/core/binary/instructions.html>
extension Parser: BinaryInstructionDecoder {
    @inlinable mutating func parseMemoryIndex() throws(WasmParserError) -> UInt32 {
        // Pre-multi-memory, the spec encodes this as a reserved zero byte, not a memory index.
        if features.contains(.multiMemory) {
            return try parseUnsigned()
        }
        let zero = try stream.consumeAny()
        guard zero == 0x00 else {
            throw makeError(.zeroExpected(actual: zero))
        }
        return 0
    }

    @inlinable func throwUnknown(_ opcode: [UInt8]) throws(WasmParserError) -> Never {
        throw makeError(.illegalOpcode(opcode))
    }

    /// Reports the prefix and the opcode in its shortest encoding, whichever length the binary used.
    @inlinable func throwUnknown(prefix: UInt8, opcode: UInt32) throws(WasmParserError) -> Never {
        var bytes = [prefix]
        var rest = opcode
        repeat {
            let byte = UInt8(rest & 0x7F)
            rest >>= 7
            bytes.append(rest == 0 ? byte : byte | 0x80)
        } while rest != 0
        throw makeError(.illegalOpcode(bytes))
    }

    @inlinable func visitUnknown(_ opcode: [UInt8]) throws(WasmParserError) -> Bool {
        try throwUnknown(opcode)
    }

    @inlinable mutating func visitBlock() throws(WasmParserError) -> BlockType { try parseResultType() }
    @inlinable mutating func visitLoop() throws(WasmParserError) -> BlockType { try parseResultType() }
    @inlinable mutating func visitIf() throws(WasmParserError) -> BlockType { try parseResultType() }
    @inlinable mutating func visitBr() throws(WasmParserError) -> UInt32 { try parseUnsigned() }
    @inlinable mutating func visitBrIf() throws(WasmParserError) -> UInt32 { try parseUnsigned() }
    @inlinable mutating func visitBrTable() throws(WasmParserError) -> BrTable {
        let labelIndices: [UInt32] = try parseVector { (s) throws(WasmParserError) in try s.parseUnsigned() }
        let labelIndex: UInt32 = try parseUnsigned()
        return BrTable(labelIndices: labelIndices, defaultIndex: labelIndex)
    }
    @inlinable mutating func visitThrow() throws(WasmParserError) -> UInt32 { try parseUnsigned() }
    @inlinable mutating func visitThrowRef() throws(WasmParserError) { /* no immediates */  }
    @inlinable mutating func visitTryTable() throws(WasmParserError) -> (blockType: BlockType, tryCatch: TryCatch) {
        let blockType = try parseResultType()
        let catches: [CatchClause] = try parseVector { (s) throws(WasmParserError) in
            let clauseId: UInt8 = try s.parseUnsigned()
            switch clauseId {
            case 0x00:
                let tagIndex: UInt32 = try s.parseUnsigned()
                let label: UInt32 = try s.parseUnsigned()
                return .catch(tagIndex: tagIndex, labelIndex: label)
            case 0x01:
                let tagIndex: UInt32 = try s.parseUnsigned()
                let label: UInt32 = try s.parseUnsigned()
                return .catchRef(tagIndex: tagIndex, labelIndex: label)
            case 0x02:
                let label: UInt32 = try s.parseUnsigned()
                return .catchAll(labelIndex: label)
            case 0x03:
                let label: UInt32 = try s.parseUnsigned()
                return .catchAllRef(labelIndex: label)
            default:
                throw s.makeError(.invalidCatchClauseId(clauseId))
            }
        }
        return (blockType, TryCatch(catches: catches))
    }
    @inlinable mutating func visitCall() throws(WasmParserError) -> UInt32 { try parseUnsigned() }
    @inlinable mutating func visitCallRef() throws(WasmParserError) -> UInt32 { try parseUnsigned() }

    @inlinable mutating func visitCallIndirect() throws(WasmParserError) -> (typeIndex: UInt32, tableIndex: UInt32) {
        let typeIndex: TypeIndex = try parseUnsigned()
        let peek = try stream.peek()

        if !features.contains(.referenceTypes) && peek != 0 {
            // Check that reserved byte is zero when reference-types is disabled
            throw makeError(.malformedIndirectCall)
        }
        let tableIndex: TableIndex = try parseUnsigned()
        return (typeIndex, tableIndex)
    }

    @inlinable mutating func visitReturnCall() throws(WasmParserError) -> UInt32 {
        try parseUnsigned()
    }

    @inlinable mutating func visitReturnCallIndirect() throws(WasmParserError) -> (typeIndex: UInt32, tableIndex: UInt32) {
        let typeIndex: TypeIndex = try parseUnsigned()
        let tableIndex: TableIndex = try parseUnsigned()
        return (typeIndex, tableIndex)
    }

    @inlinable mutating func visitReturnCallRef() throws(WasmParserError) -> UInt32 {
        try parseUnsigned()
    }

    @inlinable mutating func visitTypedSelect() throws(WasmParserError) -> WasmTypes.ValueType {
        let features = self.features
        let results = try parseVector { (s) throws(WasmParserError) in try s.parseValueType(features: features) }
        guard results.count == 1 else {
            throw makeError(.invalidResultArity(expected: 1, actual: results.count))
        }
        return results[0]
    }

    @inlinable mutating func visitLocalGet() throws(WasmParserError) -> UInt32 { try parseUnsigned() }
    @inlinable mutating func visitLocalSet() throws(WasmParserError) -> UInt32 { try parseUnsigned() }
    @inlinable mutating func visitLocalTee() throws(WasmParserError) -> UInt32 { try parseUnsigned() }
    @inlinable mutating func visitGlobalGet() throws(WasmParserError) -> UInt32 { try parseUnsigned() }
    @inlinable mutating func visitGlobalSet() throws(WasmParserError) -> UInt32 { try parseUnsigned() }
    @inlinable mutating func visitLoad(_: Instruction.Load) throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitStore(_: Instruction.Store) throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitMemorySize() throws(WasmParserError) -> UInt32 {
        try parseMemoryIndex()
    }
    @inlinable mutating func visitMemoryGrow() throws(WasmParserError) -> UInt32 {
        try parseMemoryIndex()
    }
    @inlinable mutating func visitI32Const() throws(WasmParserError) -> Int32 {
        let n: UInt32 = try parseInteger()
        return Int32(bitPattern: n)
    }
    @inlinable mutating func visitI64Const() throws(WasmParserError) -> Int64 {
        let n: UInt64 = try parseInteger()
        return Int64(bitPattern: n)
    }
    @inlinable mutating func visitF32Const() throws(WasmParserError) -> IEEE754.Float32 {
        let n = try parseFloat()
        return IEEE754.Float32(bitPattern: n)
    }
    @inlinable mutating func visitF64Const() throws(WasmParserError) -> IEEE754.Float64 {
        let n = try parseDouble()
        return IEEE754.Float64(bitPattern: n)
    }
    @inlinable mutating func visitRefNull() throws(WasmParserError) -> WasmTypes.HeapType {
        return try stream.parseHeapType(features: features)
    }
    @inlinable mutating func visitBrOnNull() throws(WasmParserError) -> UInt32 { try parseUnsigned() }
    @inlinable mutating func visitBrOnNonNull() throws(WasmParserError) -> UInt32 { try parseUnsigned() }

    @inlinable mutating func visitStructNew() throws(WasmParserError) -> UInt32 { try parseUnsigned() }
    @inlinable mutating func visitStructNewDefault() throws(WasmParserError) -> UInt32 { try parseUnsigned() }
    @inlinable mutating func visitStructGet() throws(WasmParserError) -> (typeIndex: UInt32, fieldIndex: UInt32) {
        let typeIndex: UInt32 = try parseUnsigned()
        let fieldIndex: UInt32 = try parseUnsigned()
        return (typeIndex, fieldIndex)
    }
    @inlinable mutating func visitStructGetS() throws(WasmParserError) -> (typeIndex: UInt32, fieldIndex: UInt32) {
        let typeIndex: UInt32 = try parseUnsigned()
        let fieldIndex: UInt32 = try parseUnsigned()
        return (typeIndex, fieldIndex)
    }
    @inlinable mutating func visitStructGetU() throws(WasmParserError) -> (typeIndex: UInt32, fieldIndex: UInt32) {
        let typeIndex: UInt32 = try parseUnsigned()
        let fieldIndex: UInt32 = try parseUnsigned()
        return (typeIndex, fieldIndex)
    }
    @inlinable mutating func visitStructSet() throws(WasmParserError) -> (typeIndex: UInt32, fieldIndex: UInt32) {
        let typeIndex: UInt32 = try parseUnsigned()
        let fieldIndex: UInt32 = try parseUnsigned()
        return (typeIndex, fieldIndex)
    }
    @inlinable mutating func visitArrayNew() throws(WasmParserError) -> UInt32 { try parseUnsigned() }
    @inlinable mutating func visitArrayNewDefault() throws(WasmParserError) -> UInt32 { try parseUnsigned() }
    @inlinable mutating func visitArrayNewFixed() throws(WasmParserError) -> (typeIndex: UInt32, size: UInt32) {
        let typeIndex: UInt32 = try parseUnsigned()
        let size: UInt32 = try parseUnsigned()
        return (typeIndex, size)
    }
    @inlinable mutating func visitArrayGet() throws(WasmParserError) -> UInt32 { try parseUnsigned() }
    @inlinable mutating func visitArrayGetS() throws(WasmParserError) -> UInt32 { try parseUnsigned() }
    @inlinable mutating func visitArrayGetU() throws(WasmParserError) -> UInt32 { try parseUnsigned() }
    @inlinable mutating func visitArraySet() throws(WasmParserError) -> UInt32 { try parseUnsigned() }
    @inlinable mutating func visitArrayNewData() throws(WasmParserError) -> (typeIndex: UInt32, dataIndex: UInt32) {
        let typeIndex: UInt32 = try parseUnsigned()
        let dataIndex: UInt32 = try parseUnsigned()
        return (typeIndex, dataIndex)
    }
    @inlinable mutating func visitArrayNewElem() throws(WasmParserError) -> (typeIndex: UInt32, elemIndex: UInt32) {
        let typeIndex: UInt32 = try parseUnsigned()
        let elemIndex: UInt32 = try parseUnsigned()
        return (typeIndex, elemIndex)
    }
    @inlinable mutating func visitArrayFill() throws(WasmParserError) -> UInt32 { try parseUnsigned() }
    @inlinable mutating func visitArrayCopy() throws(WasmParserError) -> (destType: UInt32, srcType: UInt32) {
        let destType: UInt32 = try parseUnsigned()
        let srcType: UInt32 = try parseUnsigned()
        return (destType, srcType)
    }
    @inlinable mutating func visitArrayInitData() throws(WasmParserError) -> (typeIndex: UInt32, dataIndex: UInt32) {
        let typeIndex: UInt32 = try parseUnsigned()
        let dataIndex: UInt32 = try parseUnsigned()
        return (typeIndex, dataIndex)
    }
    @inlinable mutating func visitArrayInitElem() throws(WasmParserError) -> (typeIndex: UInt32, elemIndex: UInt32) {
        let typeIndex: UInt32 = try parseUnsigned()
        let elemIndex: UInt32 = try parseUnsigned()
        return (typeIndex, elemIndex)
    }
    @inlinable mutating func visitRefTest(_: Instruction.RefTest) throws(WasmParserError) -> HeapType {
        try stream.parseHeapType(features: features)
    }
    @inlinable mutating func visitRefCast(_: Instruction.RefCast) throws(WasmParserError) -> HeapType {
        try stream.parseHeapType(features: features)
    }
    @inlinable mutating func visitBrOnCast() throws(WasmParserError) -> (relativeDepth: UInt32, castFrom: ReferenceType, castTo: ReferenceType) {
        try parseBrOnCastImmediates()
    }
    @inlinable mutating func visitBrOnCastFail() throws(WasmParserError) -> (relativeDepth: UInt32, castFrom: ReferenceType, castTo: ReferenceType) {
        try parseBrOnCastImmediates()
    }
    @inlinable mutating func parseBrOnCastImmediates() throws(WasmParserError) -> (relativeDepth: UInt32, castFrom: ReferenceType, castTo: ReferenceType) {
        let flags = try stream.consumeAny()
        guard flags <= 0b11 else {
            throw makeError(.invalidCastFlags(flags))
        }
        let relativeDepth: UInt32 = try parseUnsigned()
        let castFrom = ReferenceType(isNullable: flags & 0b01 != 0, heapType: try stream.parseHeapType(features: features))
        let castTo = ReferenceType(isNullable: flags & 0b10 != 0, heapType: try stream.parseHeapType(features: features))
        return (relativeDepth, castFrom, castTo)
    }

    @inlinable mutating func visitRefFunc() throws(WasmParserError) -> UInt32 { try parseUnsigned() }
    @inlinable mutating func visitMemoryInit() throws(WasmParserError) -> (dataIndex: UInt32, memory: UInt32) {
        let dataIndex: DataIndex = try parseUnsigned()
        let memory = try parseMemoryIndex()
        return (dataIndex, memory)
    }

    @inlinable mutating func visitDataDrop() throws(WasmParserError) -> UInt32 {
        try parseUnsigned()
    }

    @inlinable mutating func visitMemoryCopy() throws(WasmParserError) -> (dstMem: UInt32, srcMem: UInt32) {
        let destination = try parseMemoryIndex()
        let source = try parseMemoryIndex()
        return (destination, source)
    }

    @inlinable mutating func visitMemoryFill() throws(WasmParserError) -> UInt32 {
        try parseMemoryIndex()
    }

    @inlinable mutating func visitTableInit() throws(WasmParserError) -> (elemIndex: UInt32, table: UInt32) {
        let elementIndex: ElementIndex = try parseUnsigned()
        let tableIndex: TableIndex = try parseUnsigned()
        return (elementIndex, tableIndex)
    }
    @inlinable mutating func visitElemDrop() throws(WasmParserError) -> UInt32 {
        try parseUnsigned()
    }
    @inlinable mutating func visitTableCopy() throws(WasmParserError) -> (dstTable: UInt32, srcTable: UInt32) {
        let destination: TableIndex = try parseUnsigned()
        let source: TableIndex = try parseUnsigned()
        return (destination, source)
    }
    @inlinable mutating func visitTableFill() throws(WasmParserError) -> UInt32 {
        try parseUnsigned()
    }
    @inlinable mutating func visitTableGet() throws(WasmParserError) -> UInt32 {
        try parseUnsigned()
    }
    @inlinable mutating func visitTableSet() throws(WasmParserError) -> UInt32 {
        try parseUnsigned()
    }
    @inlinable mutating func visitTableGrow() throws(WasmParserError) -> UInt32 {
        try parseUnsigned()
    }
    @inlinable mutating func visitTableSize() throws(WasmParserError) -> UInt32 {
        try parseUnsigned()
    }
    @inlinable mutating func visitMemoryAtomicNotify() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitMemoryAtomicWait32() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitMemoryAtomicWait64() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI32AtomicRmwAdd() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI64AtomicRmwAdd() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI32AtomicRmw8AddU() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI32AtomicRmw16AddU() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI64AtomicRmw8AddU() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI64AtomicRmw16AddU() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI64AtomicRmw32AddU() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI32AtomicRmwSub() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI64AtomicRmwSub() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI32AtomicRmw8SubU() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI32AtomicRmw16SubU() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI64AtomicRmw8SubU() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI64AtomicRmw16SubU() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI64AtomicRmw32SubU() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI32AtomicRmwAnd() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI64AtomicRmwAnd() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI32AtomicRmw8AndU() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI32AtomicRmw16AndU() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI64AtomicRmw8AndU() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI64AtomicRmw16AndU() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI64AtomicRmw32AndU() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI32AtomicRmwOr() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI64AtomicRmwOr() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI32AtomicRmw8OrU() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI32AtomicRmw16OrU() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI64AtomicRmw8OrU() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI64AtomicRmw16OrU() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI64AtomicRmw32OrU() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI32AtomicRmwXor() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI64AtomicRmwXor() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI32AtomicRmw8XorU() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI32AtomicRmw16XorU() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI64AtomicRmw8XorU() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI64AtomicRmw16XorU() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI64AtomicRmw32XorU() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI32AtomicRmwXchg() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI64AtomicRmwXchg() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI32AtomicRmw8XchgU() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI32AtomicRmw16XchgU() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI64AtomicRmw8XchgU() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI64AtomicRmw16XchgU() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI64AtomicRmw32XchgU() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI32AtomicRmwCmpxchg() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI64AtomicRmwCmpxchg() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI32AtomicRmw8CmpxchgU() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI32AtomicRmw16CmpxchgU() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI64AtomicRmw8CmpxchgU() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI64AtomicRmw16CmpxchgU() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitI64AtomicRmw32CmpxchgU() throws(WasmParserError) -> MemArg { try parseMemarg() }
    @inlinable mutating func visitV128Const() throws(WasmParserError) -> V128 {
        return V128(bytes: Array(try stream.consume(count: V128.byteCount)))
    }
    @inlinable mutating func visitI8x16Shuffle() throws(WasmParserError) -> V128ShuffleMask {
        return V128ShuffleMask(lanes: Array(try stream.consume(count: V128ShuffleMask.laneCount)))
    }
    @inlinable mutating func visitSimdLane(_: Instruction.SimdLane) throws(WasmParserError) -> UInt8 {
        return try stream.consumeAny()
    }
    @inlinable mutating func visitSimdMemLane(_: Instruction.SimdMemLane) throws(WasmParserError) -> (memarg: MemArg, lane: UInt8) {
        let memarg = try parseMemarg()
        let lane = try stream.consumeAny()
        return (memarg: memarg, lane: lane)
    }
    @inlinable mutating func claimNextByte() throws(WasmParserError) -> UInt8 {
        return try stream.consumeAny()
    }
    @inlinable mutating func claimPrefixedOpcode() throws(WasmParserError) -> UInt32 {
        return try parseUnsigned()
    }

    /// Rejects the next instruction if it needs a feature that decides which opcodes exist.
    @inline(__always)
    @inlinable
    func checkOpcodeIsEnabled() throws(WasmParserError) {
        if !features.contains(.gc), let opcode = try stream.peek(), opcode == 0xFB || opcode == 0xD3 {
            throw makeError(.illegalOpcode([opcode]))
        }
    }

    /// Parse a single binary instruction.
    @inline(__always)
    @inlinable
    mutating func parseInstruction() throws(WasmParserError) -> Instruction {
        try checkOpcodeIsEnabled()
        return try parseBinaryInstruction(decoder: &self)
    }

    /// The capacity to reserve for a vector of `count` elements. A malformed
    /// count can be anything, so a vector longer than this grows as it is read.
    @inlinable
    static func initialCapacity(forCount count: UInt32) -> Int {
        Swift.min(Int(count), 1 << 17)
    }

    @inlinable
    mutating func parseConstExpression() throws(WasmParserError) -> ConstExpression {
        // Most constant expressions, such as the offsets of data segments, are
        // a single `i32.const` and `end`. Decode those here, where the caller
        // specializes them for its byte source, and anything else from the
        // start again with the general instruction decoder.
        let start = stream.currentIndex
        if try stream.peek() == 0x41 {
            _ = try stream.consumeAny()
            let value: Int32 = try stream.parseSigned()
            if try stream.peek() == 0x0B {
                _ = try stream.consumeAny()
                return ConstExpression(terminating: .i32Const(value: value))
            }
            stream.currentIndex = start
        }
        return try parseInstructionsOfConstExpression()
    }

    @usableFromInline
    mutating func parseInstructionsOfConstExpression() throws(WasmParserError) -> ConstExpression {
        var insts: [Instruction] = []
        while true {
            let instruction = try self.parseInstruction()
            insts.append(instruction)
            if case .end = instruction { break }
        }
        return ConstExpression(insts)
    }
}

/// > Note:
/// <https://webassembly.github.io/spec/core/binary/modules.html#sections>
extension Parser {
    /// > Note:
    /// <https://webassembly.github.io/spec/core/binary/modules.html#custom-section>
    @usableFromInline
    mutating func parseCustomSection(size: UInt32) throws(WasmParserError) -> CustomSection {
        let preNameIndex = stream.currentIndex
        let name = try parseName()
        let nameSize = stream.currentIndex - preNameIndex
        let contentSize = Int(size) - nameSize

        guard contentSize >= 0 else {
            throw makeError(.invalidSectionSize(size))
        }

        let bytes = try stream.consume(count: contentSize)

        return CustomSection(name: name, bytes: bytes)
    }

    /// > Note:
    /// <https://webassembly.github.io/spec/core/binary/modules.html#type-section>
    @inlinable
    mutating func parseTypeSection() throws(WasmParserError) -> [RecursiveGroup] {
        let features = self.features
        guard features.contains(.gc) else {
            return try parseVector { (s) throws(WasmParserError) in
                RecursiveGroup(types: [SubType(isFinal: true, supertypes: [], body: .function(try s.parseFunctionType(features: features)))])
            }
        }
        return try parseVector { (s) throws(WasmParserError) in try s.parseRecursiveGroup(features: features) }
    }

    /// > Note:
    /// <https://webassembly.github.io/spec/core/binary/modules.html#import-section>
    @usableFromInline
    mutating func parseImportSection() throws(WasmParserError) -> [Import] {
        let features = self.features
        return try parseVector { (s) throws(WasmParserError) in
            let module = try s.parseName()
            let name = try s.parseName()
            let descriptor = try s.parseImportDescriptor(features: features)
            return Import(module: module, name: name, descriptor: descriptor)
        }
    }

    /// > Note:
    /// <https://webassembly.github.io/spec/core/binary/modules.html#function-section>
    @inlinable
    mutating func parseFunctionSection() throws(WasmParserError) -> [TypeIndex] {
        return try parseVector { (s) throws(WasmParserError) in try s.parseUnsigned() }
    }

    /// > Note:
    /// <https://webassembly.github.io/spec/core/binary/modules.html#table-section>
    @usableFromInline
    mutating func parseTableSection() throws(WasmParserError) -> [Table] {
        let count: UInt32 = try parseUnsigned()
        var tables: [Table] = []
        for _ in 0..<count {
            // A table type starts with a reference type, which is never 0x40, so
            // 0x40 introduces a table with an initializer (typed function references).
            guard features.contains(.functionReferences), try stream.peek() == 0x40 else {
                tables.append(Table(type: try stream.parseTableType(features: features)))
                continue
            }
            _ = try stream.consumeAny()
            let reserved = try stream.consumeAny()
            guard reserved == 0x00 else {
                throw makeError(.zeroExpected(actual: reserved))
            }
            let type = try stream.parseTableType(features: features)
            let initializer = try parseConstExpression()
            tables.append(Table(type: type, initializer: initializer))
        }
        return tables
    }

    /// > Note:
    /// <https://webassembly.github.io/spec/core/binary/modules.html#memory-section>
    @usableFromInline
    mutating func parseMemorySection() throws(WasmParserError) -> [Memory] {
        let features = self.features
        return try parseVector { (s) throws(WasmParserError) in try Memory(type: s.parseLimits(features: features)) }
    }

    /// > Note:
    /// <https://webassembly.github.io/spec/core/binary/modules.html#global-section>
    @usableFromInline
    mutating func parseGlobalSection() throws(WasmParserError) -> [Global] {
        let count: UInt32 = try parseUnsigned()
        var globals: [Global] = []
        for _ in 0..<count {
            let type = try stream.parseGlobalType(features: features)
            let expression = try parseConstExpression()
            globals.append(Global(type: type, initializer: expression))
        }
        return globals
    }

    /// > Note:
    /// <https://webassembly.github.io/exception-handling/core/binary/modules.html#tag-section>
    @usableFromInline
    mutating func parseTagSection() throws(WasmParserError) -> [Tag] {
        return try parseVector { (s) throws(WasmParserError) in
            let attribute: UInt8 = try s.parseUnsigned()
            guard attribute == 0 else { throw s.makeError(.invalidTagAttribute(attribute)) }
            let typeIndex: TypeIndex = try s.parseUnsigned()
            return Tag(type: typeIndex)
        }
    }

    /// > Note:
    /// <https://webassembly.github.io/spec/core/binary/modules.html#export-section>
    @usableFromInline
    mutating func parseExportSection() throws(WasmParserError) -> [Export] {
        let features = self.features
        return try parseVector { (s) throws(WasmParserError) in
            let name = try s.parseName()
            let descriptor = try s.parseExportDescriptor(features: features)
            return Export(name: name, descriptor: descriptor)
        }
    }

    /// > Note:
    /// <https://webassembly.github.io/spec/core/binary/modules.html#start-section>
    @usableFromInline
    mutating func parseStartSection() throws(WasmParserError) -> FunctionIndex {
        return try parseUnsigned()
    }

    /// > Note:
    /// <https://webassembly.github.io/spec/core/binary/modules.html#element-section>
    @inlinable
    mutating func parseElementSection() throws(WasmParserError) -> [ElementSegment] {
        let count: UInt32 = try parseUnsigned()
        var segments: [ElementSegment] = []
        for _ in 0..<count {
            let flag = try ElementSegment.Flag(rawValue: parseUnsigned())

            let type: ReferenceType
            let segment: ElementSegment
            let mode: ElementSegment.Mode

            if flag.contains(.isPassiveOrDeclarative) {
                if flag.contains(.isDeclarative) {
                    mode = .declarative
                } else {
                    mode = .passive
                }
            } else {
                let table: TableIndex

                if flag.contains(.hasTableIndex) {
                    table = try parseUnsigned()
                } else {
                    table = 0
                }

                let offset = try parseConstExpression()
                mode = .active(table: table, offset: offset)
            }

            if flag.segmentHasRefType {
                let valueType = try stream.parseValueType(features: features)

                guard case .ref(let refType) = valueType else {
                    throw makeError(.expectedRefType(actual: valueType))
                }

                type = refType
            } else if features.contains(.functionReferences) && !flag.contains(.usesExpressions) {
                // A segment listing function indices only holds non-null functions.
                type = ReferenceType(isNullable: false, heapType: .funcRef)
            } else {
                type = .funcRef
            }

            if flag.segmentHasElemKind {
                // `elemkind` parsing as defined in the spec
                let elemKind = try parseUnsigned() as UInt32
                guard elemKind == 0x00 else {
                    throw makeError(.unexpectedElementKind(expected: 0x00, actual: elemKind))
                }
            }

            if flag.contains(.usesExpressions) {
                let initCount: UInt32 = try parseUnsigned()
                var expressions: [ConstExpression] = []
                for _ in 0..<initCount {
                    expressions.append(try parseConstExpression())
                }
                segment = ElementSegment(type: type, initializer: expressions, mode: mode)
            } else {
                let initCount: UInt32 = try parseUnsigned()
                var indices: [UInt32] = []
                indices.reserveCapacity(Self.initialCapacity(forCount: initCount))
                for _ in 0..<initCount {
                    indices.append(try parseUnsigned() as UInt32)
                }
                segment = ElementSegment(type: type, functionIndices: indices, mode: mode)
            }

            segments.append(segment)
        }
        return segments
    }

    /// > Note:
    /// <https://webassembly.github.io/spec/core/binary/modules.html#code-section>
    @inlinable
    mutating func parseCodeSection() throws(WasmParserError) -> [Code] {
        let features = self.features
        let count: UInt32 = try parseUnsigned()
        var codes: [Code] = []
        codes.reserveCapacity(Self.initialCapacity(forCount: count))
        for _ in 0..<count {
            let size = try parseUnsigned() as UInt32
            let bodyStart = stream.currentIndex
            // Expand each group of locals as it is read. A body over the limit is still read
            // to the end of its groups, so that a malformed group is reported first.
            let groupCount: UInt32 = try stream.parseUnsigned()
            var totalLocals: UInt64 = 0
            var locals: [ValueType] = []
            for _ in 0..<groupCount {
                let n: UInt32 = try stream.parseUnsigned()
                let type = try stream.parseValueType(features: features)
                totalLocals += UInt64(n)
                if totalLocals < limits.maxFunctionLocals {
                    locals.append(contentsOf: repeatElement(type, count: Int(n)))
                }
            }
            guard totalLocals < limits.maxFunctionLocals else {
                throw makeError(.tooManyLocals(totalLocals, limit: limits.maxFunctionLocals))
            }
            let expressionStart = stream.currentIndex
            let expressionBytes = try stream.consume(
                count: Int(size) - (expressionStart - bodyStart)
            )
            codes.append(
                Code(
                    locals: locals, expression: expressionBytes,
                    offset: expressionStart, bodyOffset: bodyStart, features: features
                )
            )
        }
        return codes
    }

    /// > Note:
    /// <https://webassembly.github.io/spec/core/binary/modules.html#data-section>
    @inlinable
    mutating func parseDataSection() throws(WasmParserError) -> [DataSegment] {
        let count: UInt32 = try parseUnsigned()
        var segments: [DataSegment] = []
        segments.reserveCapacity(Self.initialCapacity(forCount: count))
        for _ in 0..<count {
            let kind: UInt32 = try parseUnsigned()
            switch kind {
            case 0:
                let offset = try parseConstExpression()
                let initializer = try stream.parseVectorBytes()
                segments.append(.active(.init(index: 0, offset: offset, initializer: initializer)))

            case 1:
                segments.append(try .passive(stream.parseVectorBytes()))

            case 2:
                let index: UInt32 = try parseUnsigned()
                let offset = try parseConstExpression()
                let initializer = try stream.parseVectorBytes()
                segments.append(.active(.init(index: index, offset: offset, initializer: initializer)))
            default:
                throw makeError(.malformedDataSegmentKind(kind))
            }
        }
        return segments
    }

    /// > Note:
    /// <https://webassembly.github.io/spec/core/binary/modules.html#data-count-section>
    @usableFromInline
    mutating func parseDataCountSection() throws(WasmParserError) -> UInt32 {
        return try parseUnsigned()
    }
}

public enum ParsingPayload {
    case header(version: [UInt8])
    case customSection(CustomSection)
    case typeSection([RecursiveGroup])
    case importSection([Import])
    case functionSection([TypeIndex])
    case tableSection([Table])
    case memorySection([Memory])
    case globalSection([Global])
    case tagSection([Tag])
    case exportSection([Export])
    case startSection(FunctionIndex)
    case elementSection([ElementSegment])
    case codeSection([Code])
    case dataSection([DataSegment])
    case dataCount(UInt32)
}

/// > Note:
/// <https://webassembly.github.io/spec/core/binary/modules.html#binary-module>
extension Parser {
    /// > Note:
    /// <https://webassembly.github.io/spec/core/binary/modules.html#binary-magic>
    @usableFromInline
    mutating func parseMagicNumber() throws(WasmParserError) {
        let magicNumber = try stream.consume(count: 4)
        guard magicNumber.elementsEqual(WASM_MAGIC) else {
            throw makeError(.invalidMagicNumber(.init(magicNumber)))
        }
    }

    /// > Note:
    /// <https://webassembly.github.io/spec/core/binary/modules.html#binary-version>
    @usableFromInline
    mutating func parseVersion() throws(WasmParserError) -> [UInt8] {
        let version = try Array(stream.consume(count: 4))
        guard version == [0x01, 0x00, 0x00, 0x00] else {
            throw makeError(.unknownVersion(.init(version)))
        }
        return version
    }

    @usableFromInline
    struct OrderTracking {
        @usableFromInline
        enum Order: UInt8 {
            case initial = 0
            case type
            case _import
            case function
            case table
            case memory
            case tag
            case global
            case export
            case start
            case element
            case dataCount
            case code
            case data
        }

        @usableFromInline
        var last: Order = .initial

        @inlinable
        mutating func track(order: Order, parser: Parser) throws(WasmParserError) {
            guard last.rawValue < order.rawValue else {
                throw parser.makeError(.sectionOutOfOrder)
            }
            last = order
        }
    }

    /// Attempts to parse a chunk of the Wasm binary stream.
    ///
    /// - Returns: A `ParsingPayload` if the parsing was successful, otherwise `nil`.
    ///
    /// > Note:
    /// <https://webassembly.github.io/spec/core/binary/modules.html#binary-module>
    ///
    /// The following example demonstrates how to use the `Parser` to parse a Wasm binary stream:
    ///
    /// ```swift
    /// import WasmParser
    ///
    /// var parser = Parser(bytes: [
    ///     0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x06, 0x01, 0x60,
    ///     0x01, 0x7e, 0x01, 0x7e, 0x03, 0x02, 0x01, 0x00, 0x07, 0x07, 0x01, 0x03,
    ///     0x66, 0x61, 0x63, 0x00, 0x00, 0x0a, 0x17, 0x01, 0x15, 0x00, 0x20, 0x00,
    ///     0x50, 0x04, 0x7e, 0x42, 0x01, 0x05, 0x20, 0x00, 0x20, 0x00, 0x42, 0x01,
    ///     0x7d, 0x10, 0x00, 0x7e, 0x0b, 0x0b
    /// ])
    ///
    /// while let payload = try parser.parseNext() {
    ///     switch payload {
    ///     case .header(let version):
    ///         print("Wasm version: \(version)")
    ///     default: break
    ///     }
    /// }
    /// ```
    @inlinable
    public mutating func parseNext() throws(WasmParserError) -> ParsingPayload? {
        switch nextParseTarget {
        case .header:
            try parseMagicNumber()
            let version = try parseVersion()
            self.nextParseTarget = .section
            return .header(version: version)
        case .section:
            guard try !stream.hasReachedEnd() else {
                return nil
            }
            let sectionID = try stream.consumeAny()
            let sectionSize: UInt32 = try parseUnsigned()
            let sectionStart = stream.currentIndex

            let payload: ParsingPayload
            let order: OrderTracking.Order?
            switch sectionID {
            case 0:
                order = nil
                payload = .customSection(try parseCustomSection(size: sectionSize))
            case 1:
                order = .type
                payload = .typeSection(try parseTypeSection())
            case 2:
                order = ._import
                payload = .importSection(try parseImportSection())
            case 3:
                order = .function
                payload = .functionSection(try parseFunctionSection())
            case 4:
                order = .table
                payload = .tableSection(try parseTableSection())
            case 5:
                order = .memory
                payload = .memorySection(try parseMemorySection())
            case 6:
                order = .global
                payload = .globalSection(try parseGlobalSection())
            case 7:
                order = .export
                payload = .exportSection(try parseExportSection())
            case 8:
                order = .start
                payload = .startSection(try parseStartSection())
            case 9:
                order = .element
                payload = .elementSection(try parseElementSection())
            case 10:
                order = .code
                payload = .codeSection(try parseCodeSection())
            case 11:
                order = .data
                payload = .dataSection(try parseDataSection())
            case 12:
                order = .dataCount
                payload = .dataCount(try parseDataCountSection())
            case 13 where features.contains(.exceptionHandling):
                order = .tag
                payload = .tagSection(try parseTagSection())
            default:
                throw makeError(.malformedSectionID(sectionID))
            }
            if let order = order {
                try orderTracking.track(order: order, parser: self)
            }
            let expectedSectionEnd = sectionStart + Int(sectionSize)
            guard expectedSectionEnd == stream.currentIndex else {
                throw makeError(
                    .sectionSizeMismatch(
                        sectionID: sectionID,
                        expected: expectedSectionEnd,
                        actual: offset
                    )
                )
            }
            return payload
        }
    }
}

/// A map of names by its index.
public typealias NameMap = [UInt32: String]

/// Parsed names from a name section subsection.
public enum ParsedNames {
    /// Subsection 0: Module name.
    case moduleName(String)
    /// Subsection 1: Function names.
    case functions(NameMap)
    /// Subsection 2: Local names (funcIndex → [localIndex → name]).
    case locals([UInt32: NameMap])
    /// Subsection 3: Label names (funcIndex → [labelIndex → name]).
    case labels([UInt32: NameMap])
    /// Subsection 4: Type names.
    case types(NameMap)
    /// Subsection 5: Table names.
    case tables(NameMap)
    /// Subsection 6: Memory names.
    case memories(NameMap)
    /// Subsection 7: Global names.
    case globals(NameMap)
    /// Subsection 8: Element segment names.
    case elements(NameMap)
    /// Subsection 9: Data segment names.
    case dataSegments(NameMap)
    /// Subsection 11: Tag names.
    case tags(NameMap)
}

/// A parser for the name custom section.
///
/// > Note: <https://webassembly.github.io/spec/core/appendix/custom.html#name-section>
public struct NameSectionParser<Source: ByteStreamSource> {
    var stream: ByteStream<Source>

    public init(stream: Source) {
        self.stream = ByteStream(stream)
    }

    /// Parses the entire name section.
    ///
    /// - Throws: If the stream is malformed or the section is invalid.
    /// - Returns: A list of parsed names.
    public mutating func parseAll() throws(WasmParserError) -> [ParsedNames] {
        var results: [ParsedNames] = []
        while try !stream.hasReachedEnd() {
            let id = try stream.consumeAny()
            guard let result = try Self.parseNameSubsection(type: id, stream: &stream) else {
                continue
            }
            results.append(result)
        }
        return results
    }

    static func parseNameSubsection(type: UInt8, stream: inout ByteStream<Source>) throws(WasmParserError) -> ParsedNames? {
        let size = try stream.parseUnsigned(UInt32.self)
        switch type {
        case 0: return .moduleName(try stream.parseName())
        case 1: return .functions(try parseNameMap(stream: &stream))
        case 2: return .locals(try parseIndirectNameMap(stream: &stream))
        case 3: return .labels(try parseIndirectNameMap(stream: &stream))
        case 4: return .types(try parseNameMap(stream: &stream))
        case 5: return .tables(try parseNameMap(stream: &stream))
        case 6: return .memories(try parseNameMap(stream: &stream))
        case 7: return .globals(try parseNameMap(stream: &stream))
        case 8: return .elements(try parseNameMap(stream: &stream))
        case 9: return .dataSegments(try parseNameMap(stream: &stream))
        case 11: return .tags(try parseNameMap(stream: &stream))
        default:
            _ = try stream.consume(count: Int(size))
            return nil
        }
    }

    static func parseNameMap(stream: inout ByteStream<Source>) throws(WasmParserError) -> NameMap {
        var nameMap: NameMap = [:]
        _ = try stream.parseVector { (stream) throws(WasmParserError) in
            let index = try stream.parseUnsigned(UInt32.self)
            let name = try stream.parseName()
            nameMap[index] = name
        }
        return nameMap
    }

    static func parseIndirectNameMap(stream: inout ByteStream<Source>) throws(WasmParserError) -> [UInt32: NameMap] {
        var map: [UInt32: NameMap] = [:]
        _ = try stream.parseVector { (stream) throws(WasmParserError) in
            let outerIndex = try stream.parseUnsigned(UInt32.self)
            map[outerIndex] = try parseNameMap(stream: &stream)
        }
        return map
    }
}

// MARK: - File Type Detection

/// The type of a WebAssembly binary file.
public enum WasmFileType: Equatable, Sendable {
    /// A core WebAssembly module (version 1)
    case coreModule
    /// A WebAssembly component (version 0x0d, layer 1)
    case component
    /// Unknown or invalid WebAssembly file
    case unknown
}

/// Detect the type of a WebAssembly binary file from its header.
///
/// This function classifies the 8-byte WebAssembly header to determine
/// whether it identifies a core module or a component.
///
/// - Parameter header: The first 8 bytes of the WebAssembly binary file.
/// - Returns: The detected file type
public func detectWasmFileType(_ header: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8)) -> WasmFileType {
    // Check magic number: \0asm (uses WASM_MAGIC as source of truth)
    guard
        header.0 == WASM_MAGIC[0] && header.1 == WASM_MAGIC[1]
            && header.2 == WASM_MAGIC[2] && header.3 == WASM_MAGIC[3]
    else {
        return .unknown
    }

    // Check version and layer bytes:
    // - Core module: version=0x01, 0x00 and layer=0x00, 0x00
    // - Component:   version=0x0d, 0x00 and layer=0x01, 0x00
    switch (header.4, header.5, header.6, header.7) {
    case (0x01, 0x00, 0x00, 0x00):
        return .coreModule
    case (0x0d, 0x00, 0x01, 0x00):
        return .component
    default:
        return .unknown
    }
}
