import WasmParser

/// Parse a given byte array as a WebAssembly binary format file
/// > Note: <https://webassembly.github.io/spec/core/binary/index.html>
public func parseWasm(bytes: [UInt8], features: WasmFeatureSet = .default) throws(WasmKitError) -> Module {
    let parser = Parser(bytes: bytes, features: features)
    let module = try parseModule(parser: parser, features: features)
    return module
}

/// Parse a module together with native code `wasmkit aot` generated for its functions.
///
/// Every function of the module that has the shape of a function `precompiled` provides runs as
/// that native code; the rest of the module behaves as if it had been loaded with
/// ``parseWasm(bytes:features:)``. The module can be the stripped module `wasmkit aot` wrote
/// together with the code, or any build of the module: a later build, after its own code was
/// edited and it was linked again, still runs the functions that did not change natively.
///
/// - Parameters:
///   - bytes: The module.
///   - precompiled: The type `wasmkit aot` generated.
/// - Throws: When `bytes` is a stripped module generated together with other code.
public func parseWasm<Code: PrecompiledCode>(
    bytes: [UInt8], features: WasmFeatureSet = .default, precompiled: Code.Type
) throws(WasmKitError) -> Module {
    let parser = Parser(bytes: bytes, features: features)
    var module = try parseModule(parser: parser, features: features, allowsPrecompiledCode: true)
    module.precompiled = try PrecompiledModuleCode(precompiled, module: module)
    return module
}

/// Parse a given byte slice as a WebAssembly binary format file
/// > Note: <https://webassembly.github.io/spec/core/binary/index.html>
public func parseWasm(bytes: ArraySlice<UInt8>, features: WasmFeatureSet = .default) throws -> Module {
    let parser = Parser(bytes: bytes, features: features)
    let module = try parseModule(parser: parser, features: features)
    return module
}

/// > Note:
/// <https://webassembly.github.io/spec/core/binary/modules.html#binary-module>
func parseModule<Source: ByteStreamSource>(
    parser: consuming WasmParser.Parser<Source>, features: WasmFeatureSet = .default,
    allowsPrecompiledCode: Bool = false
) throws(WasmKitError) -> Module {
    var types: [FunctionType] = []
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
            if customSection.name == aotMarkerSectionName, !allowsPrecompiledCode {
                // The bodies of the precompiled functions are placeholders that trap.
                throw WasmKitError(
                    "this module was stripped by `wasmkit aot`; load it with parseWasm(bytes:precompiled:) and the code generated with it"
                )
            }
            customSections.append(customSection)
        case .typeSection(let typeSection):
            types = typeSection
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
        let funcType = try Module.resolveType(funcTypeIndex, typeSection: types)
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
