import WasmParser
import WasmTypes

public struct Encoder {
    public var output: [UInt8] = []

    public init() {}

    public mutating func writeHeader() {
        output.append(contentsOf: [
            0x00, 0x61, 0x73, 0x6D,  // magic
            0x01, 0x00, 0x00, 0x00,  // version
        ])
    }

    public mutating func writeComponentHeader() {
        output.append(contentsOf: [
            0x00, 0x61, 0x73, 0x6D,  // magic
            0x0D, 0x00,  // version 13
            0x01, 0x00,  // layer 1 (component)
        ])
    }

    public mutating func section<E: Error>(id: UInt8, _ sectionContent: (inout Encoder) throws(E) -> Void) throws(E) {
        output.append(id)
        var contentEncoder = Encoder()
        try sectionContent(&contentEncoder)
        writeUnsignedLEB128(UInt32(contentEncoder.output.count))
        output.append(contentsOf: contentEncoder.output)
    }

    mutating func append<T: RawRepresentable<UInt8>>(_ value: T) {
        output.append(value.rawValue)
    }

    mutating func section<E: Error>(
        id: UInt8,
        placement: CustomSectionDecl.SectionKind,
        customSections: [CustomSectionDecl],
        _ body: (inout Encoder) throws(E) -> Void
    ) throws(E) {
        for cs in customSections where cs.placement == .before(placement) {
            encodeCustomSection(cs)
        }
        var contentEncoder = Encoder()
        try body(&contentEncoder)
        if !contentEncoder.output.isEmpty {
            output.append(id)
            writeUnsignedLEB128(UInt32(contentEncoder.output.count))
            output.append(contentsOf: contentEncoder.output)
        }
        for cs in customSections where cs.placement == .after(placement) {
            encodeCustomSection(cs)
        }
    }

    mutating func encodeCustomSection(_ cs: CustomSectionDecl) {
        section(id: 0) { encoder in
            cs.name.encode(to: &encoder)
            encoder.output.append(contentsOf: cs.content)
        }
    }

    public mutating func encodeVector<Source: Collection, E: Error>(
        _ values: Source, encodeElement: (Source.Element, inout Encoder) throws(E) -> Void
    ) throws(E) {
        writeUnsignedLEB128(UInt32(values.count))
        for value in values {
            try encodeElement(value, &self)
        }
    }

    public mutating func encodeVector<Source: Collection, Element: WasmEncodable>(_ values: Source, transform: (Source.Element) -> (Element)) {
        encodeVector(
            values,
            encodeElement: { element, encoder in
                transform(element).encode(to: &encoder)
            })
    }

    public mutating func encodeVector<Source: Collection>(_ values: Source) where Source.Element: WasmEncodable {
        encodeVector(values, encodeElement: { $0.encode(to: &$1) })
    }

    public mutating func encodeByteVector(_ values: [UInt8]) {
        writeUnsignedLEB128(UInt32(values.count))
        output.append(contentsOf: values)
    }

    public mutating func encode<T: WasmEncodable>(_ value: T) {
        value.encode(to: &self)
    }

    public mutating func writeUnsignedLEB128<T: UnsignedInteger & FixedWidthInteger>(_ value: T) {
        var value = value
        repeat {
            var byte = UInt8(value & 0b0111_1111)
            value >>= 7
            if value != 0 {
                byte |= 0b1000_0000
            }
            output.append(byte)
        } while value != 0
    }

    public mutating func writeSignedLEB128<T: SignedInteger & FixedWidthInteger>(_ value: T) {
        func leb128LoopUntil(_ until: (T, UInt8) -> Bool) {
            var value = value
            while true {
                let byte = UInt8(value & 0b0111_1111)
                value >>= 7
                if until(value, byte) {
                    output.append(byte)
                    break
                } else {
                    output.append(byte | 0b1000_0000)
                }
            }
        }

        if value < 0 {
            leb128LoopUntil { value, byte in
                return value == -1 && (byte & 0b0100_0000) != 0
            }
        } else {
            leb128LoopUntil { value, byte in
                return value == 0 && (byte & 0b0100_0000) == 0
            }
        }
    }

    mutating func writeExpression(lexer: inout Lexer, wat: inout Wat) throws(WatParserError) {
        var parser = ExpressionParser<ExpressionEncoder>(lexer: lexer, features: wat.features)
        var exprEncoder = ExpressionEncoder()
        try parser.parse(visitor: &exprEncoder, wat: &wat)
        try exprEncoder.visitEnd()
        output.append(contentsOf: exprEncoder.encoder.output)
        lexer = parser.parser.lexer
    }

    mutating func writeInstruction(lexer: inout Lexer, wat: inout Wat) throws(WatParserError) {
        var parser = ExpressionParser<ExpressionEncoder>(lexer: lexer, features: wat.features)
        var exprEncoder = ExpressionEncoder()
        guard try parser.instruction(visitor: &exprEncoder, wat: &wat) else {
            throw WatParserError("unexpected end of instruction", location: lexer.location())
        }
        try exprEncoder.visitEnd()
        output.append(contentsOf: exprEncoder.encoder.output)
        lexer = parser.parser.lexer
    }
}

public protocol WasmEncodable {
    func encode(to encoder: inout Encoder)
}

extension ValueType: WasmEncodable {
    public func encode(to encoder: inout Encoder) {
        switch self {
        case .i32: encoder.output.append(0x7F)
        case .i64: encoder.output.append(0x7E)
        case .f32: encoder.output.append(0x7D)
        case .f64: encoder.output.append(0x7C)
        case .v128: encoder.output.append(0x7B)
        case .ref(let refType): encoder.encode(refType)
        }
    }
}

extension ReferenceType: WasmEncodable {
    public func encode(to encoder: inout Encoder) {
        switch (isNullable, heapType) {
        // Use short form when available
        case (true, .abstract(let abstract)): encoder.output.append(abstract.binaryEncoding)
        default:
            encoder.output.append(isNullable ? 0x63 : 0x64)
            encoder.encode(heapType)
        }
    }
}

extension HeapType: WasmEncodable {
    public func encode(to encoder: inout Encoder) {
        switch self {
        case .abstract(let abstract): encoder.output.append(abstract.binaryEncoding)
        case .concrete(let typeIndex):
            // Note that the typeIndex is decoded as s33,
            // so we need to encode it as signed.
            encoder.writeSignedLEB128(Int64(typeIndex))
        }
    }
}

extension FunctionType: WasmEncodable {
    public func encode(to encoder: inout Encoder) {
        encoder.output.append(0x60)
        encoder.writeUnsignedLEB128(UInt32(parameters.count))
        for param in parameters {
            param.encode(to: &encoder)
        }
        encoder.writeUnsignedLEB128(UInt32(results.count))
        for result in results {
            result.encode(to: &encoder)
        }
    }
}

extension StorageType: WasmEncodable {
    public func encode(to encoder: inout Encoder) {
        switch self {
        case .value(let valueType): encoder.encode(valueType)
        case .packed(.i8): encoder.output.append(0x78)
        case .packed(.i16): encoder.output.append(0x77)
        }
    }
}

extension FieldType: WasmEncodable {
    public func encode(to encoder: inout Encoder) {
        encoder.encode(storage)
        encoder.output.append(isMutable ? 0x01 : 0x00)
    }
}

extension CompositeType: WasmEncodable {
    public func encode(to encoder: inout Encoder) {
        switch self {
        case .function(let functionType):
            encoder.encode(functionType)
        case .structType(let structType):
            encoder.output.append(0x5F)
            encoder.encodeVector(structType.fields)
        case .arrayType(let arrayType):
            encoder.output.append(0x5E)
            encoder.encode(arrayType.element)
        }
    }
}

extension SubType: WasmEncodable {
    public func encode(to encoder: inout Encoder) {
        if isFinal, supertypes.isEmpty {
            encoder.encode(body)
            return
        }
        encoder.output.append(isFinal ? 0x4F : 0x50)
        encoder.encodeVector(supertypes) { index, encoder in
            encoder.writeUnsignedLEB128(index)
        }
        encoder.encode(body)
    }
}

extension TableType: WasmEncodable {
    public func encode(to encoder: inout Encoder) {
        elementType.encode(to: &encoder)
        limits.encode(to: &encoder)
    }
}

struct ElementExprCollector: AnyInstructionVisitor {
    public typealias VisitorError = WatParserError
    public var binaryOffset: Int = 0
    private(set) var items: [[Instruction]] = []
    private var currentItem: [Instruction] = []

    var isAllRefFunc: Bool {
        items.allSatisfy { item in
            if item.count == 1, case .refFunc = item[0] { return true }
            return false
        }
    }

    mutating func parse(indices: WatParser.ElementDecl.Indices, wat: inout Wat) throws(WatParserError) {
        switch indices {
        case .elementExprList(let lexer):
            var parser = ExpressionParser<ElementExprCollector>(lexer: lexer, features: wat.features)
            try parser.parseElemExprList(visitor: &self, wat: &wat)
        case .functionList(let lexer):
            try self.parseFunctionList(lexer: lexer, wat: wat)
        }
    }

    private mutating func addFunctionIndex(_ index: UInt32) {
        items.append([.refFunc(functionIndex: index)])
    }

    private mutating func parseFunctionList(lexer: Lexer, wat: Wat) throws(WatParserError) {
        var parser = Parser(lexer)
        while let funcUse = try parser.takeIndexOrId() {
            let (_, funcIndex) = try wat.functionsMap.resolve(use: funcUse)
            addFunctionIndex(UInt32(funcIndex))
        }
    }

    mutating func visit(_ instruction: Instruction) {
        currentItem.append(instruction)
    }

    mutating func finishItem() {
        items.append(currentItem)
        currentItem = []
    }
}

extension WAT.WatParser.ElementDecl {
    func encode(to encoder: inout Encoder, wat: inout Wat) throws(WatParserError) {
        func isMemory64(tableIndex: Int) throws(WatParserError) -> Bool {
            guard tableIndex < wat.tablesMap.count else { return false }
            return try wat.tablesMap[tableIndex].type.resolve(wat.types).limits.isMemory64
        }

        var flags: UInt32 = 0
        var tableIndex: UInt32? = nil
        var isPassive = false
        var hasTableIndex = false
        // The element type a segment of function indices (flags 0-3) has: with
        // typed function references, such a segment only holds non-null functions.
        let indexListType: ReferenceType =
            wat.features.contains(.functionReferences) ? ReferenceType(isNullable: false, heapType: .funcRef) : .funcRef
        let type = isFunctionIndexList ? indexListType : try self.type.resolve(wat.types)

        var collector = ElementExprCollector()
        try collector.parse(indices: indices, wat: &wat)
        // Use the function index representation when it gives the segment its type.
        let useExpression = !collector.isAllRefFunc || type != indexListType
        // Without an explicit type, the segment has this one (flags 0 and 4).
        let implicitType = useExpression ? ReferenceType.funcRef : indexListType

        switch self.mode {
        case .active(let table, _):
            let index: Int?
            if let table {
                index = try wat.tablesMap.resolve(use: table).index
            } else {
                index = nil
            }
            if type != implicitType || (index != nil && index != 0) {
                // has index
                flags |= 0b0010
                tableIndex = UInt32(index ?? 0)
                hasTableIndex = true
            }
        case .passive:
            // is passive
            flags |= 0b0001
            isPassive = true
        case .declarative:
            // is declarative
            flags |= 0b0011
            isPassive = true
        case .inline:
            fatalError("Inline element segment should be replaced with active mode")
        }

        if useExpression {
            // use expression
            flags |= 0b0100
        }

        encoder.writeUnsignedLEB128(flags)
        if let tableIndex = tableIndex {
            encoder.writeUnsignedLEB128(tableIndex)
        }
        if case .active(_, let offset) = self.mode {
            switch offset {
            case .expression(var lexer):
                try encoder.writeExpression(lexer: &lexer, wat: &wat)
            case .singleInstruction(var lexer):
                try encoder.writeInstruction(lexer: &lexer, wat: &wat)
            case .synthesized(let offset):
                var exprEncoder = ExpressionEncoder()
                if try isMemory64(tableIndex: Int(tableIndex ?? 0)) {
                    try exprEncoder.visitI64Const(value: Int64(offset))
                } else {
                    try exprEncoder.visitI32Const(value: Int32(offset))
                }
                try exprEncoder.visitEnd()
                encoder.output.append(contentsOf: exprEncoder.encoder.output)
            }
        }
        if isPassive || hasTableIndex {
            if useExpression {
                encoder.encode(type)
            } else {
                // Write ExternKind.func
                encoder.writeUnsignedLEB128(UInt8(0x00))
            }
        }

        if useExpression {
            try encoder.encodeVector(collector.items) { item, encoder throws(WatParserError) in
                var exprEncoder = ExpressionEncoder()
                for instruction in item {
                    try exprEncoder.visit(instruction)
                }
                try exprEncoder.visitEnd()
                encoder.output.append(contentsOf: exprEncoder.encoder.output)
            }
        } else {
            encoder.encodeVector(collector.items) { item, encoder in
                guard item.count == 1, case .refFunc(let funcIndex) = item[0] else { fatalError("non-ref.func item in non-expression mode") }
                encoder.writeUnsignedLEB128(funcIndex)
            }
        }
    }
}

extension String: WasmEncodable {
    public func encode(to encoder: inout Encoder) {
        encoder.writeUnsignedLEB128(UInt32(utf8.count))
        encoder.output.append(contentsOf: utf8)
    }
}

extension Export: WasmEncodable {
    public func encode(to encoder: inout Encoder) {
        encoder.encode(name)
        switch descriptor {
        case .function(let index):
            encoder.output.append(0x00)
            encoder.writeUnsignedLEB128(UInt32(index))
        case .table(let index):
            encoder.output.append(0x01)
            encoder.writeUnsignedLEB128(UInt32(index))
        case .memory(let index):
            encoder.output.append(0x02)
            encoder.writeUnsignedLEB128(UInt32(index))
        case .global(let index):
            encoder.output.append(0x03)
            encoder.writeUnsignedLEB128(UInt32(index))
        case .tag(let index):
            encoder.output.append(0x04)
            encoder.writeUnsignedLEB128(UInt32(index))
        }
    }
}

extension WatParser.GlobalDecl {
    func encode(to encoder: inout Encoder, wat: inout Wat) throws(WatParserError) {
        let type = try self.type.resolve(wat.types)
        encoder.encode(type)
        guard case .definition(var expr) = kind else {
            fatalError("imported global declaration should not be encoded here")
        }
        try encoder.writeExpression(lexer: &expr, wat: &wat)
    }
}

extension WatParser.TableDecl {
    func encode(to encoder: inout Encoder, wat: inout Wat) throws(WatParserError) {
        let type = try self.type.resolve(wat.types)
        guard var initializer else {
            type.encode(to: &encoder)
            return
        }
        // A table with an initializer (typed function references).
        encoder.output.append(contentsOf: [0x40, 0x00])
        type.encode(to: &encoder)
        try encoder.writeExpression(lexer: &initializer, wat: &wat)
    }
}

extension WatParser.MemoryDecl: WasmEncodable {
    public func encode(to encoder: inout Encoder) {
        encoder.encode(type)
    }
}

extension Limits: WasmEncodable {
    public func encode(to encoder: inout Encoder) {
        var flags = 0
        if max != nil {
            flags |= 0b0001
        }
        if shared {
            flags |= 0b0010
        }
        if isMemory64 {
            flags |= 0b0100
        }

        encoder.output.append(UInt8(flags))
        encoder.writeUnsignedLEB128(min)
        if let max = max {
            encoder.writeUnsignedLEB128(max)
        }
    }
}

extension GlobalType: WasmEncodable {
    public func encode(to encoder: inout Encoder) {
        encoder.encode(self.valueType)
        switch self.mutability {
        case .constant:
            encoder.output.append(0x00)
        case .variable:
            encoder.output.append(0x01)
        }
    }
}

extension Import: WasmEncodable {
    public func encode(to encoder: inout Encoder) {
        encoder.encode(module)
        encoder.encode(name)
        encoder.encode(descriptor)
    }
}

extension ImportDescriptor: WasmEncodable {
    package func encode(to encoder: inout Encoder) {
        switch self {
        case .function(let typeIndex):
            encoder.output.append(0x00)
            encoder.writeUnsignedLEB128(UInt32(typeIndex))
        case .table(let tableType):
            encoder.output.append(0x01)
            tableType.encode(to: &encoder)
        case .memory(let memoryType):
            encoder.output.append(0x02)
            memoryType.encode(to: &encoder)
        case .global(let globalType):
            encoder.output.append(0x03)
            globalType.encode(to: &encoder)
        case .tag(let typeIndex):
            encoder.output.append(0x04)
            encoder.output.append(0x00)  // attribute: exception
            encoder.writeUnsignedLEB128(UInt32(typeIndex))
        }
    }
}

extension WatParser.DataSegmentDecl.Offset {
    func encode(to encoder: inout Encoder, wat: inout Wat, isMemory64: Bool) throws(WatParserError) {
        switch self {
        case .source(var offset):
            try encoder.writeExpression(lexer: &offset, wat: &wat)
        case .synthesized(let index):
            var exprEncoder = ExpressionEncoder()
            if isMemory64 {
                try exprEncoder.visitI64Const(value: Int64(index))
            } else {
                try exprEncoder.visitI32Const(value: Int32(index))
            }
            try exprEncoder.visitEnd()
            encoder.output.append(contentsOf: exprEncoder.encoder.output)
        }
    }
}

extension WatParser.DataSegmentDecl {
    func encode(to encoder: inout Encoder, wat: inout Wat) throws(WatParserError) {
        func isMemory64(memoryIndex: Int) -> Bool {
            guard memoryIndex < wat.memories.count else { return false }
            return wat.memories[memoryIndex].type.isMemory64
        }
        switch (self.memory, self.offset) {
        case (nil, let offset?):
            // active with default memory
            encoder.output.append(0x00)
            try offset.encode(to: &encoder, wat: &wat, isMemory64: isMemory64(memoryIndex: 0))
        case (nil, nil):
            // passive
            encoder.output.append(0x01)
        case (let memory?, let offset?):
            let memoryIndex = try wat.memories.resolve(use: memory).index
            if memoryIndex == 0 {
                // active with default memory
                encoder.output.append(0x00)
            } else {
                // active with explicit memory index
                encoder.output.append(0x02)
                encoder.writeUnsignedLEB128(UInt32(memoryIndex))
            }
            try offset.encode(to: &encoder, wat: &wat, isMemory64: isMemory64(memoryIndex: memoryIndex))
        case (_?, nil):
            // `WatParser` rejects this shape, so it cannot be reached from text.
            throw WatParserError("data segment with a memory index requires an offset", location: nil)
        }
        encoder.encodeByteVector(data)
    }
}

public struct ExpressionEncoder: BinaryInstructionEncoder {
    public typealias VisitorError = WatParserError
    public var binaryOffset: Int = 0
    public var encoder = Encoder()
    public var hasDataSegmentInstruction: Bool = false

    public init() {}

    mutating func encodeUnsigned<T: UnsignedInteger & FixedWidthInteger>(_ value: T) {
        encoder.writeUnsignedLEB128(value)
    }
    mutating func encodeSigned<T: SignedInteger & FixedWidthInteger>(_ value: T) {
        encoder.writeSignedLEB128(value)
    }
    mutating func encodeByte(_ value: UInt8) {
        encoder.output.append(value)
    }
    mutating func encodeFixedWidth<T: FixedWidthInteger>(_ value: T) {
        let value = value.littleEndian
        withUnsafeBytes(of: value) { bytes in
            encoder.output.append(contentsOf: bytes)
        }
    }

    // MARK: Special instructions
    public mutating func visitTypedSelect(type: ValueType) {
        encodeInstruction([0x1C])
        encodeByte(0x01)  // number of result types
        encodeImmediates(type: type)
    }

    // MARK: InstructionEncoder conformance

    public mutating func encodeInstruction(_ opcode: [UInt8]) {
        encoder.output.append(contentsOf: opcode)
    }
    public mutating func encodeImmediates(blockType: WasmParser.BlockType) {
        switch blockType {
        case .empty: encoder.output.append(0x40)
        case .type(let valueType): encoder.encode(valueType)
        case .funcType(let typeIndex):
            encoder.writeSignedLEB128(Int64(typeIndex))
        }
    }
    public mutating func encodeImmediates(dataIndex: UInt32) {
        hasDataSegmentInstruction = true
        encodeUnsigned(dataIndex)
    }
    public mutating func encodeImmediates(dataIndex: UInt32, memory: UInt32) {
        // For memory 0, encoding the memory index yields the single 0x00 the pre-multi-memory reserved byte produced.
        encodeImmediates(dataIndex: dataIndex)
        encodeUnsigned(memory)
    }
    public mutating func encodeImmediates(elemIndex: UInt32) { encodeUnsigned(elemIndex) }
    public mutating func encodeImmediates(functionIndex: UInt32) { encodeUnsigned(functionIndex) }
    public mutating func encodeImmediates(globalIndex: UInt32) { encodeUnsigned(globalIndex) }
    public mutating func encodeImmediates(localIndex: UInt32) { encodeUnsigned(localIndex) }
    public mutating func encodeImmediates(typeIndex: UInt32) { encodeUnsigned(typeIndex) }
    public mutating func encodeImmediates(memarg: WasmParser.MemArg) {
        if memarg.memory == 0 {
            encodeUnsigned(UInt(memarg.align))
        } else {
            // Multi-memory: bit 6 of the flags says the memory index follows them.
            encodeUnsigned(UInt(memarg.align | 0x40))
            encodeUnsigned(memarg.memory)
        }
        encodeUnsigned(memarg.offset)
    }
    public mutating func encodeImmediates(lane: UInt8) { encoder.output.append(lane) }
    public mutating func encodeImmediates(memarg: WasmParser.MemArg, lane: UInt8) {
        encodeImmediates(memarg: memarg)
        encodeImmediates(lane: lane)
    }
    public mutating func encodeImmediates(lanes: WasmTypes.V128ShuffleMask) {
        encoder.output.append(contentsOf: lanes.lanes)
    }
    public mutating func encodeImmediates(memory: UInt32) { encodeUnsigned(memory) }
    public mutating func encodeImmediates(relativeDepth: UInt32) { encodeUnsigned(relativeDepth) }
    public mutating func encodeImmediates(table: UInt32) { encodeUnsigned(table) }
    public mutating func encodeImmediates(targets: WasmParser.BrTable) {
        encoder.encodeVector(targets.labelIndices) { value, encoder in
            encoder.writeUnsignedLEB128(value)
        }
        encodeUnsigned(targets.defaultIndex)
    }
    public mutating func encodeImmediates(type: WasmTypes.ValueType) { encoder.encode(type) }
    public mutating func encodeImmediates(type: WasmTypes.HeapType) { encoder.encode(type) }
    public mutating func encodeImmediates(value: Int32) { encodeSigned(value) }
    public mutating func encodeImmediates(value: Int64) { encodeSigned(value) }
    public mutating func encodeImmediates(value: WasmTypes.V128) { encoder.output.append(contentsOf: value.bytes) }
    public mutating func encodeImmediates(value: WasmParser.IEEE754.Float32) { encodeFixedWidth(value.bitPattern) }
    public mutating func encodeImmediates(value: WasmParser.IEEE754.Float64) { encodeFixedWidth(value.bitPattern) }
    public mutating func encodeImmediates(tagIndex: UInt32) { encodeUnsigned(tagIndex) }
    public mutating func encodeImmediates(blockType: WasmParser.BlockType, tryCatch: WasmParser.TryCatch) {
        encodeImmediates(blockType: blockType)
        encoder.writeUnsignedLEB128(UInt32(tryCatch.catches.count))
        for clause in tryCatch.catches {
            switch clause {
            case .catch(let tagIndex, let labelIndex):
                encoder.output.append(0x00)
                encoder.writeUnsignedLEB128(tagIndex)
                encoder.writeUnsignedLEB128(labelIndex)
            case .catchRef(let tagIndex, let labelIndex):
                encoder.output.append(0x01)
                encoder.writeUnsignedLEB128(tagIndex)
                encoder.writeUnsignedLEB128(labelIndex)
            case .catchAll(let labelIndex):
                encoder.output.append(0x02)
                encoder.writeUnsignedLEB128(labelIndex)
            case .catchAllRef(let labelIndex):
                encoder.output.append(0x03)
                encoder.writeUnsignedLEB128(labelIndex)
            }
        }
    }
    public mutating func encodeImmediates(dstMem: UInt32, srcMem: UInt32) {
        encodeUnsigned(dstMem)
        encodeUnsigned(srcMem)
    }
    public mutating func encodeImmediates(dstTable: UInt32, srcTable: UInt32) {
        encodeUnsigned(dstTable)
        encodeUnsigned(srcTable)
    }
    public mutating func encodeImmediates(elemIndex: UInt32, table: UInt32) {
        encodeUnsigned(elemIndex)
        encodeUnsigned(table)
    }
    public mutating func encodeImmediates(typeIndex: UInt32, tableIndex: UInt32) {
        encodeUnsigned(typeIndex)
        encodeUnsigned(tableIndex)
    }
    public mutating func encodeImmediates(typeIndex: UInt32, fieldIndex: UInt32) {
        encodeUnsigned(typeIndex)
        encodeUnsigned(fieldIndex)
    }
    public mutating func encodeImmediates(typeIndex: UInt32, size: UInt32) {
        encodeUnsigned(typeIndex)
        encodeUnsigned(size)
    }
    public mutating func encodeImmediates(typeIndex: UInt32, dataIndex: UInt32) {
        encodeUnsigned(typeIndex)
        encodeImmediates(dataIndex: dataIndex)
    }
    public mutating func encodeImmediates(typeIndex: UInt32, elemIndex: UInt32) {
        encodeUnsigned(typeIndex)
        encodeUnsigned(elemIndex)
    }
    public mutating func encodeImmediates(destType: UInt32, srcType: UInt32) {
        encodeUnsigned(destType)
        encodeUnsigned(srcType)
    }
    public mutating func encodeImmediates(relativeDepth: UInt32, castFrom: WasmTypes.ReferenceType, castTo: WasmTypes.ReferenceType) {
        var flags: UInt8 = 0
        if castFrom.isNullable { flags |= 0b01 }
        if castTo.isNullable { flags |= 0b10 }
        encodeByte(flags)
        encodeUnsigned(relativeDepth)
        encoder.encode(castFrom.heapType)
        encoder.encode(castTo.heapType)
    }
}

func encode(module: inout Wat, options: EncodeOptions) throws(WatParserError) -> [UInt8] {
    var encoder = Encoder()
    encoder.writeHeader()

    var codeEncoder = Encoder()
    let functions = module.functionsMap.compactMap { (function: WatParser.FunctionDecl) -> ([WatParser.LocalDecl], WatParser.FunctionDecl)? in
        guard case .definition(let locals, _) = function.kind else {
            return nil
        }
        return (locals, function)
    }
    var functionSection: [UInt32] = []
    var tagSection: [UInt32] = []
    var hasDataSegmentInstruction = false
    var functionLabelNames: [[(Int, String)]] = []

    // Implicit types are added to the type section in source order, so a tag's
    // type is resolved right before the first function defined after it.
    let tagDefinitions = module.tagsMap.definitions()
    func resolveTagTypes(upTo definedFunctionCount: Int) throws(WatParserError) {
        while tagSection.count < tagDefinitions.count,
            module.definedFunctionCountsBeforeTags[tagSection.count] <= definedFunctionCount
        {
            let typeIndex = try module.types.resolveIndex(use: tagDefinitions[tagSection.count].typeUse)
            tagSection.append(UInt32(typeIndex))
        }
    }

    if !functions.isEmpty {
        try codeEncoder.encodeVector(
            functions,
            encodeElement: { source, encoder throws(WatParserError) in
                let (locals, function) = source
                try resolveTagTypes(upTo: functionSection.count)
                var exprEncoder = ExpressionEncoder()
                // Encode locals
                var localsEntries: [(type: ValueType, count: UInt32)] = []
                for local in locals {
                    let type = try local.type.resolve(module.types)
                    if localsEntries.last?.type == type {
                        localsEntries[localsEntries.count - 1].count += 1
                    } else {
                        localsEntries.append((type: type, count: 1))
                    }
                }
                exprEncoder.encoder.encodeVector(localsEntries) { local, encoder in
                    encoder.writeUnsignedLEB128(local.count)
                    local.type.encode(to: &encoder)
                }
                let parseResult = try function.parse(visitor: &exprEncoder, wat: &module, features: module.features)
                functionSection.append(UInt32(parseResult.typeIndex))
                functionLabelNames.append(parseResult.labelNames)
                // TODO?
                try exprEncoder.visitEnd()
                encoder.writeUnsignedLEB128(UInt(exprEncoder.encoder.output.count))
                encoder.output.append(contentsOf: exprEncoder.encoder.output)
                hasDataSegmentInstruction = hasDataSegmentInstruction || exprEncoder.hasDataSegmentInstruction
            })
    }

    try resolveTagTypes(upTo: functions.count)

    let cs = module.customSections
    for section in cs where section.placement == .before(.first) {
        encoder.encodeCustomSection(section)
    }

    // Section 1: Type section
    encoder.section(id: 0x01, placement: .type, customSections: cs) { encoder in
        if !module.types.isEmpty || !module.types.explicitGroups.isEmpty {
            let types = module.types
            func subType(at index: Int) -> SubType {
                if let declared = types[index].declared {
                    return SubType(isFinal: declared.isFinal, supertypes: declared.supertypes, body: declared.body)
                }
                return SubType(isFinal: true, supertypes: [], body: .function(types[index].type.signature))
            }
            var groups: [(range: Range<Int>, isRec: Bool)] = []
            var covered = 0
            for group in types.explicitGroups {
                groups += (covered..<group.range.lowerBound).map { ($0..<$0 + 1, false) }
                groups.append(group)
                covered = group.range.upperBound
            }
            groups += (covered..<types.count).map { ($0..<$0 + 1, false) }
            encoder.encodeVector(groups) { group, encoder in
                if group.isRec {
                    encoder.output.append(0x4E)
                    encoder.encodeVector(group.range.map(subType(at:)))
                } else {
                    encoder.encode(subType(at: group.range.lowerBound))
                }
            }
        }
    }

    // Section 2: Import section
    encoder.section(id: 0x02, placement: .import, customSections: cs) { encoder in
        if !module.imports.isEmpty {
            encoder.encodeVector(module.imports)
        }
    }

    // Section 3: Function section
    encoder.section(id: 0x03, placement: .func, customSections: cs) { encoder in
        if !functionSection.isEmpty {
            encoder.encodeVector(functionSection) { typeIndex, encoder in
                encoder.writeUnsignedLEB128(UInt32(typeIndex))
            }
        }
    }

    // Section 4: Table section
    let tables = module.tablesMap.definitions()
    try encoder.section(id: 0x04, placement: .table, customSections: cs) { encoder throws(WatParserError) in
        if !tables.isEmpty {
            try encoder.encodeVector(tables) { table, encoder throws(WatParserError) in
                try table.encode(to: &encoder, wat: &module)
            }
        }
    }

    // Section 5: Memory section
    let memories = module.memories.definitions()
    encoder.section(id: 0x05, placement: .memory, customSections: cs) { encoder in
        if !memories.isEmpty {
            encoder.encodeVector(memories)
        }
    }

    // Section 13: Tag section
    // Note: tagsec is placed between memsec and globalsec in the module grammar.
    // https://webassembly.github.io/exception-handling/core/binary/modules.html#binary-module
    if !tagSection.isEmpty {
        encoder.section(id: 0x0D) { encoder in
            encoder.encodeVector(tagSection) { typeIndex, encoder in
                encoder.output.append(0x00)  // attribute: exception
                encoder.writeUnsignedLEB128(typeIndex)
            }
        }
    }

    // Section 6: Global section
    let globals = module.globals.definitions()
    try encoder.section(id: 0x06, placement: .global, customSections: cs) { encoder throws(WatParserError) in
        if !globals.isEmpty {
            try encoder.encodeVector(globals) { global, encoder throws(WatParserError) in
                try global.encode(to: &encoder, wat: &module)
            }
        }
    }

    // Section 7: Export section
    encoder.section(id: 0x07, placement: .export, customSections: cs) { encoder in
        if !module.exports.isEmpty {
            encoder.encodeVector(module.exports) { export, encoder in
                export.encode(to: &encoder)
            }
        }
    }

    // Section 8: Start section
    encoder.section(id: 0x08, placement: .start, customSections: cs) { encoder in
        if let start = module.start {
            encoder.writeUnsignedLEB128(start)
        }
    }

    // Section 9: Element section
    try encoder.section(id: 0x09, placement: .elem, customSections: cs) { encoder throws(WatParserError) in
        if !module.elementsMap.isEmpty {
            try encoder.encodeVector(module.elementsMap) { element, encoder throws(WatParserError) in
                try element.encode(to: &encoder, wat: &module)
            }
        }
    }

    // Section 12: DataCount section
    encoder.section(id: 0x0C, placement: .datacount, customSections: cs) { encoder in
        if !module.data.isEmpty, hasDataSegmentInstruction {
            encoder.writeUnsignedLEB128(UInt32(module.data.count))
        }
    }

    // Section 10: Code section
    encoder.section(id: 0x0A, placement: .code, customSections: cs) { encoder in
        encoder.output.append(contentsOf: codeEncoder.output)
    }

    // Section 11: Data section
    try encoder.section(id: 0x0B, placement: .data, customSections: cs) { encoder throws(WatParserError) in
        if !module.data.isEmpty {
            try encoder.encodeVector(module.data) { data, encoder throws(WatParserError) in
                try data.encode(to: &encoder, wat: &module)
            }
        }
    }

    // (Optional) Name Section
    if options.nameSection {
        try encodeNameSection(module: &module, options: options, encoder: &encoder, functions: functions, functionLabelNames: functionLabelNames)
    }

    // `(after last)` goes after everything, including the name section
    for section in cs where section.placement == .after(.last) {
        encoder.encodeCustomSection(section)
    }

    return encoder.output
}

/// Helper to encode a name map subsection (index → name pairs, names without a "$" prefix)
private func encodeNameMapSubsection(
    id: UInt8,
    entries: some Collection<(Int, String)>,
    encoder: inout Encoder
) {
    encoder.section(id: id) { encoder in
        encoder.encodeVector(Array(entries)) { entry, encoder in
            let (index, name) = entry
            encoder.writeUnsignedLEB128(UInt(index))
            encoder.encode(name)
        }
    }
}

/// The name map entries for the declarations in `decls` that have a name: the `@name`
/// annotation if one is given, which takes precedence, or else the `$id` without its `$`.
private func nameMapEntries<Decl: NamedFieldDecl>(
    _ decls: some Sequence<Decl>,
    nameAnnotation: (Decl) -> String? = { _ in nil }
) -> [(Int, String)] {
    decls.enumerated().compactMap { i, decl -> (Int, String)? in
        if let annotation = nameAnnotation(decl) { return (i, annotation) }
        guard let name = decl.id else { return nil }
        return (i, String(name.value.dropFirst()))
    }
}

/// Encodes the name custom section with all available name subsections.
/// Subsections are emitted in ascending ID order as required by the spec.
private func encodeNameSection(
    module: inout Wat,
    options: EncodeOptions,
    encoder: inout Encoder,
    functions: [([WatParser.LocalDecl], WatParser.FunctionDecl)],
    functionLabelNames: [[(Int, String)]]
) throws(WatParserError) {
    let hasModuleName = module.id != nil
    let functionNames = nameMapEntries(module.functionsMap, nameAnnotation: { $0.nameAnnotation })
    var localNames: [(Int, [(Int, String)])] = []
    for (funcDefIndex, entry) in functions.enumerated() {
        let (locals, function) = entry
        // Find the function's index in the module (accounting for imports)
        let importFuncCount = module.functionsMap.count(where: { decl in
            if case .imported = decl.kind { return true }
            return false
        })
        let funcIndex = importFuncCount + funcDefIndex

        // Collect parameter names from the function's type use
        var paramNames: [(Int, String)] = []
        if let inline = function.typeUse.inline {
            let resolved = try inline.resolve(module.types)
            for (i, name) in resolved.parameterNames.enumerated() {
                if let name {
                    paramNames.append((i, name.value))
                }
            }
        }

        // Collect local names (offset by parameter count)
        let paramCount: Int
        if let inline = function.typeUse.inline {
            paramCount = try inline.resolve(module.types).signature.parameters.count
        } else if let typeIndex = function.typeUse.index {
            let resolvedIndex: Int
            switch typeIndex {
            case .index(let idx, _): resolvedIndex = Int(idx)
            case .id: resolvedIndex = 0  // Approximate; full resolution not needed for name count
            }
            if resolvedIndex < module.types.count {
                paramCount = module.types[resolvedIndex].type.signature.parameters.count
            } else {
                paramCount = 0
            }
        } else {
            paramCount = 0
        }

        for (i, local) in locals.enumerated() {
            if let name = local.id {
                paramNames.append((paramCount + i, name.value))
            }
        }

        if !paramNames.isEmpty {
            localNames.append((funcIndex, paramNames))
        }
    }
    let importFuncCount = module.functionsMap.count(where: { decl in
        if case .imported = decl.kind { return true }
        return false
    })
    let labelNames: [(Int, [(Int, String)])] = functionLabelNames.enumerated().compactMap { funcDefIndex, names in
        guard !names.isEmpty else { return nil }
        return (importFuncCount + funcDefIndex, names)
    }
    let typeNames = nameMapEntries(module.types)
    let tableNames = nameMapEntries(module.tablesMap)
    let memoryNames = nameMapEntries(module.memories)
    let globalNames = nameMapEntries(module.globals)
    let elemNames = nameMapEntries(module.elementsMap)
    let dataNames = nameMapEntries(module.data)
    let tagNames = nameMapEntries(module.tagsMap, nameAnnotation: { $0.nameAnnotation })
    let fieldNames = module.types.enumerated().compactMap { i, decl -> (Int, [(Int, String)])? in
        guard !decl.fieldNames.isEmpty else { return nil }
        return (i, decl.fieldNames.map { ($0.value, $0.key) }.sorted { $0.0 < $1.0 })
    }

    let hasAnyNames =
        hasModuleName || !functionNames.isEmpty || !localNames.isEmpty
        || !labelNames.isEmpty || !typeNames.isEmpty || !tableNames.isEmpty || !memoryNames.isEmpty
        || !globalNames.isEmpty || !elemNames.isEmpty || !dataNames.isEmpty || !fieldNames.isEmpty
        || !tagNames.isEmpty

    guard hasAnyNames else { return }

    encoder.section(id: 0) { encoder in
        encoder.encode("name")

        if let moduleName = module.id {
            encoder.section(id: 0) { encoder in
                encoder.encode(moduleName.nameValue)
            }
        }
        if !functionNames.isEmpty {
            encodeNameMapSubsection(id: 1, entries: functionNames, encoder: &encoder)
        }
        if !localNames.isEmpty {
            encoder.section(id: 2) { encoder in
                encoder.encodeVector(localNames) { entry, encoder in
                    let (funcIndex, names) = entry
                    encoder.writeUnsignedLEB128(UInt(funcIndex))
                    encoder.encodeVector(names) { local, encoder in
                        let (localIndex, name) = local
                        encoder.writeUnsignedLEB128(UInt(localIndex))
                        encoder.encode(String(name.dropFirst()))
                    }
                }
            }
        }
        if !labelNames.isEmpty {
            encoder.section(id: 3) { encoder in
                encoder.encodeVector(labelNames) { entry, encoder in
                    let (funcIndex, names) = entry
                    encoder.writeUnsignedLEB128(UInt(funcIndex))
                    encoder.encodeVector(names) { label, encoder in
                        let (labelIndex, name) = label
                        encoder.writeUnsignedLEB128(UInt(labelIndex))
                        encoder.encode(String(name.dropFirst()))
                    }
                }
            }
        }
        if !typeNames.isEmpty {
            encodeNameMapSubsection(id: 4, entries: typeNames, encoder: &encoder)
        }
        if !tableNames.isEmpty {
            encodeNameMapSubsection(id: 5, entries: tableNames, encoder: &encoder)
        }
        if !memoryNames.isEmpty {
            encodeNameMapSubsection(id: 6, entries: memoryNames, encoder: &encoder)
        }
        if !globalNames.isEmpty {
            encodeNameMapSubsection(id: 7, entries: globalNames, encoder: &encoder)
        }
        if !elemNames.isEmpty {
            encodeNameMapSubsection(id: 8, entries: elemNames, encoder: &encoder)
        }
        if !dataNames.isEmpty {
            encodeNameMapSubsection(id: 9, entries: dataNames, encoder: &encoder)
        }
        if !fieldNames.isEmpty {
            encoder.section(id: 10) { encoder in
                encoder.encodeVector(fieldNames) { entry, encoder in
                    let (typeIndex, names) = entry
                    encoder.writeUnsignedLEB128(UInt(typeIndex))
                    encoder.encodeVector(names) { field, encoder in
                        let (fieldIndex, name) = field
                        encoder.writeUnsignedLEB128(UInt(fieldIndex))
                        encoder.encode(String(name.dropFirst()))
                    }
                }
            }
        }
        if !tagNames.isEmpty {
            encodeNameMapSubsection(id: 11, entries: tagNames, encoder: &encoder)
        }
    }
}
