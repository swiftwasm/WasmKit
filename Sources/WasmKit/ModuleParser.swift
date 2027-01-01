import WasmParser

/// Parse a given byte array as a WebAssembly binary format file
/// > Note: <https://webassembly.github.io/spec/core/binary/index.html>
public func parseWasm(bytes: [UInt8], features: WasmFeatureSet = .default) throws(WasmKitError) -> Module {
    let parser = Parser(bytes: bytes, features: features)
    let module = try parseModule(parser: parser, features: features)
    return module
}

/// Parse a given byte slice as a WebAssembly binary format file
/// > Note: <https://webassembly.github.io/spec/core/binary/index.html>
public func parseWasm(bytes: ArraySlice<UInt8>, features: WasmFeatureSet = .default) throws -> Module {
    let parser = Parser(bytes: bytes, features: features)
    let module = try parseModule(parser: parser, features: features)
    return module
}

/// Parse the given memory as a WebAssembly binary format file, without copying it
///
/// The module keeps referring to `memory` for its function bodies and data segments,
/// so the memory must neither change nor go away until `deallocate` is called. Use it
/// to parse a file mapped into memory:
///
/// ```swift
/// let module = try parseWasm(takingOwnershipOf: mapping) { mapping in
///     munmap(UnsafeMutableRawPointer(mutating: mapping.baseAddress), mapping.count)
/// }
/// ```
///
/// Functions are read when they are first called. If the mapped file is written to
/// before then, they change, and if it is truncated, the process crashes.
///
/// - Parameters:
///   - memory: The bytes of the WebAssembly binary file to parse
///   - features: Enabled WebAssembly features for parsing
///   - deallocate: Called once with `memory` when nothing refers to it anymore, on any
///     thread. That is before this function returns if it throws an error.
/// > Note: <https://webassembly.github.io/spec/core/binary/index.html>
public func parseWasm(
    takingOwnershipOf memory: UnsafeRawBufferPointer,
    features: WasmFeatureSet = .default,
    deallocate: @escaping @Sendable (UnsafeRawBufferPointer) -> Void
) throws(WasmKitError) -> Module {
    return try parseWasm(bytes: ByteSlice(takingOwnershipOf: memory, deallocate: deallocate), features: features)
}

func parseWasm(bytes: ByteSlice, features: WasmFeatureSet = .default) throws(WasmKitError) -> Module {
    let parser = Parser(bytes: bytes, features: features)
    return try parseModule(parser: parser, features: features)
}

/// > Note:
/// <https://webassembly.github.io/spec/core/binary/modules.html#binary-module>
func parseModule(parser: consuming WasmParser.Parser, features: WasmFeatureSet = .default) throws(WasmKitError) -> Module {
    var types = TypeSection([])
    var typeIndices: [TypeIndex] = []
    var codes: [Code] = []
    var tables: [WasmParser.Table] = []
    var memories: [MemoryType] = []
    var globals: [WasmParser.Global] = []
    var tags: [WasmParser.Tag] = []
    var elements: [ElementSegment] = []
    var data: [DataSegment] = []
    var start: FunctionIndex?
    var imports: [Import] = []
    var exports: [Export] = []
    var customSections: [CustomSection] = []
    var dataCount: UInt32?

    while let payload = try WasmKitError.wrap({ () throws(WasmParserError) in try parser.parseNext() }) {
        switch payload {
        case .header: break
        case .customSection(let customSection):
            customSections.append(customSection)
        case .typeSection(let typeSection):
            types = TypeSection(typeSection)
        case .importSection(let importSection):
            imports = importSection
        case .functionSection(let types):
            typeIndices = types
        case .tableSection(let tableSection):
            tables = tableSection
        case .memorySection(let memorySection):
            memories = memorySection.map { $0.type }
        case .globalSection(let globalSection):
            globals = globalSection
        case .tagSection(let tagSection):
            tags = tagSection
        case .exportSection(let exportSection):
            exports = exportSection
        case .startSection(let functionIndex):
            start = functionIndex
        case .elementSection(let elementSection):
            elements = elementSection
        case .codeSection(let codeSection):
            codes = codeSection
        case .dataSection(let dataSection):
            data = dataSection
        case .dataCount(let count):
            dataCount = count
        }
    }

    guard typeIndices.count == codes.count else {
        throw
            WasmKitError(
                message: .inconsistentFunctionAndCodeLength(
                    functionCount: typeIndices.count,
                    codeCount: codes.count
                ),
                offset: parser.offset
            )
    }

    if let dataCount = dataCount, dataCount != UInt32(data.count) {
        throw
            WasmKitError(
                message: .inconsistentDataCountAndDataSectionLength(
                    dataCount: dataCount,
                    dataSection: data.count
                ),
                offset: parser.offset
            )
    }

    let functions = try codes.enumerated().map { index, code throws(WasmKitError) in
        // SAFETY: The number of typeIndices is guaranteed to be the same as the number of codes
        let funcTypeIndex = typeIndices[index]
        let funcType = try types.functionType(at: funcTypeIndex)
        return GuestFunction(
            type: funcType,
            code: code
        )
    }

    return Module(
        types: types,
        functions: functions,
        elements: elements,
        data: data,
        start: start,
        imports: imports,
        exports: exports,
        globals: globals,
        memories: memories,
        tables: tables,
        tags: tags,
        customSections: customSections,
        features: features,
        dataCount: dataCount
    )
}
