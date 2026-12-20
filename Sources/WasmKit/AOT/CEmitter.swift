import WasmParser
import WasmTypes

/// Experimental whole-module C backend. Callers supply a streaming output sink.
package struct CEmitter {
    let module: Module
    let signatures: [FunctionType]
    let typeIDs: [FunctionType: Int]
    let continuationStackEndOffset: Int

    package static let literalContinuationFormatVersion = 6
    static let linkedFrameContinuationFormatVersion = 8
    package static let continuationFormatVersion = 11

    package init(module: Module) throws {
        try ModuleValidator(module: module).validate()
        guard
            module.imports.allSatisfy({
                if case .function = $0.descriptor { return true }
                return false
            }),
            module.memoryTypes.count <= 1,
            module.memoryTypes.allSatisfy({ !$0.isMemory64 && !$0.shared }),
            module.tableTypes.count <= 1,
            module.tableTypes.allSatisfy({ !$0.limits.isMemory64 && $0.elementType == .funcRef }),
            module.tags.isEmpty, module.tableInitializers.allSatisfy({ $0 == nil })
        else { throw AOTError("unsupported module state (requires scalar wasm32 with function imports)") }
        self.module = module
        signatures = try module.importedFunctionTypes.map { try module.types.functionType(at: $0) } + module.functions.map(\.type)
        var ids: [FunctionType: Int] = [:]
        for type in signatures {
            try Self.check(type)
            if ids[type] == nil { ids[type] = ids.count }
        }
        typeIDs = ids

        // Reuse the body validator that runs during eager interpreter translation.
        // Supply inert imports and leave the original start to the native instance.
        var validationModule = module
        validationModule.dropStartFunction()
        let configuration = EngineConfiguration(threadingModel: .token, compilationMode: .eager)
        let store = Store(engine: Engine(configuration: configuration))
        continuationStackEndOffset = Execution.continuationStackEndOffset(store: store)
        var imports = Imports()
        for (index, entry) in module.imports.enumerated() {
            imports.define(
                module: entry.module, name: entry.name,
                Function(store: store, type: signatures[index]) { _, _ in
                    throw AOTError("validation cannot invoke an import")
                })
        }
        _ = try validationModule.instantiate(store: store, imports: imports)
    }

    package var functionCount: Int { module.functions.count }

    /// The size of a function's body in the module, in bytes.
    package func bodySize(_ index: Int) -> Int { module.functions[index].code.expression.count }

    /// Select small integer leaves for inlining. Use the same lowering that
    /// emits the leaf so eligibility and code generation share one check.
    package func inlineableContinuationCallees(
        of index: Int, eligibility: inout [UInt32: Bool]
    ) throws -> Set<UInt32> {
        let body = try ContinuationCatalogKey.describe(module.functions[index])
        var targets: Set<UInt32> = []
        for case .direct(let target) in body.callees {
            if eligibility[target] == nil {
                let local = Int(target) - module.importedFunctionTypes.count
                eligibility[target] =
                    module.functions.indices.contains(local)
                    && module.functions[local].code.expression.count <= 64
                    && (try? lowerTypedContinuationLeaf(target)) != nil
            }
            if eligibility[target] == true { targets.insert(target) }
        }
        return targets
    }

    private func lowerTypedContinuationLeaf(_ target: FunctionIndex) throws -> CFunctionEmitter {
        let callee = module.functions[Int(target) - module.importedFunctionTypes.count]
        let signature = callee.type
        guard (signature.parameters + signature.results).allSatisfy({ $0 == .i32 || $0 == .i64 })
        else { throw AOTError("typed continuation leaves require integer signatures") }
        var emitter = try CFunctionEmitter(module: self, function: callee, typedLeaf: true)
        var parser = ExpressionParser(code: callee.code)
        while let visit = try parser.parse() { try visit(visitor: &emitter) }
        return emitter
    }

    static func check(_ type: FunctionType) throws {
        guard type.results.count <= 1 else { throw AOTError("multiple results are unsupported") }
        for value in type.parameters + type.results { _ = try cType(value) }
    }

    static func cType(_ type: ValueType) throws -> String {
        switch type {
        case .i32: return "uint32_t"
        case .i64: return "uint64_t"
        case .f32: return "float"
        case .f64: return "double"
        default: throw AOTError("unsupported value type \(type)")
        }
    }

    static func decode(_ bits: String, as type: ValueType) -> String {
        switch type {
        case .i32: return "((uint32_t)\(bits))"
        case .f32: return "wk_decode_f32(\(bits))"
        case .f64: return "wk_decode_f64(\(bits))"
        default: return bits
        }
    }

    static func encode(_ value: String, as type: ValueType) -> String {
        switch type {
        case .f32: return "wk_bits32(\(value))"
        case .f64: return "wk_bits64(\(value))"
        default: return value
        }
    }

    static func declaration(_ type: FunctionType, name: String) throws -> String {
        let result = try type.results.first.map(cType) ?? "void"
        let parameters = try type.parameters.enumerated().map { "\(try cType($0.element)) p\($0.offset)" }
        return "\(result) \(name)(\((["wk_instance *ctx"] + parameters).joined(separator: ", ")))"
    }

    package func emitHeader(to write: (String) throws -> Void) throws {
        try write(Self.runtimeHeader)
    }

    /// Emits a scalar function that uses the interpreter's frame and its
    /// linked entry and continuation PCs.
    func emitContinuationFunction(
        _ index: Int, typedCallees: Set<FunctionIndex> = [], symbolPrefix: String = "wk_continuation", bindLiterals: Bool = false,
        splitClosedResumes: Bool = false, to write: (String) throws -> Void
    ) throws -> (calls: [CContinuationSite], usesMemory: Bool, usesUnreachable: Bool, usesIntegerTraps: Bool) {
        let function = module.functions[index]
        let layout = try StackLayout(
            type: function.type, locals: function.code.locals, codeSize: function.code.expression.count)
        var emitter = try CFunctionEmitter(
            module: self, function: function, continuationLayout: layout, typedCallees: typedCallees, bindLiterals: bindLiterals,
            splitClosedResumes: splitClosedResumes)
        var parser = ExpressionParser(code: function.code)
        while let visit = try parser.parse() { try visit(visitor: &emitter) }
        try write(
            """
            #include "_CWasmKit.h"
            #define WK_STACK_END_OFFSET \(continuationStackEndOffset)
            unsigned \(symbolPrefix)_abi(void) { return WASMKIT_TC_CHOICE; }
            unsigned \(symbolPrefix)_stack_end_offset(void) { return WK_STACK_END_OFFSET; }

            #if WK_CONTINUATION_INSTRUMENT
            static _Atomic uint64_t \(symbolPrefix)_profile[3];
            uint64_t \(symbolPrefix)_count(unsigned index) {
                return atomic_load_explicit(&\(symbolPrefix)_profile[index], memory_order_relaxed);
            }
            #define WK_COUNT_ENTER(sp) atomic_fetch_add_explicit(&\(symbolPrefix)_profile[((sp)[-2] & 1) ? 2 : 0], 1, memory_order_relaxed)
            #define WK_COUNT_CALL() atomic_fetch_add_explicit(&\(symbolPrefix)_profile[1], 1, memory_order_relaxed)
            #else
            #define WK_COUNT_ENTER(sp) ((void)0)
            #define WK_COUNT_CALL() ((void)0)
            #endif

            """)
        if emitter.continuationCalls.contains(where: { $0.frameOperandSlots != 0 }) {
            try write(CContinuationCall.cFrameDispatchSupport)
        }
        let typedTargets = emitter.continuationCalls.compactMap { site -> FunctionIndex? in
            guard case .direct(let call) = site, call.isTyped else { return nil }
            return call.callee
        }
        for target in Set(typedTargets).sorted() {
            let typed = try lowerTypedContinuationLeaf(target)
            let signature = typed.function.type
            let result = try signature.results.first.map(Self.cType) ?? "void"
            let parameters = try signature.parameters.enumerated().map {
                "\(try Self.cType($0.element)) p\($0.offset)"
            }
            try write("#define wk_typed_\(target) \(symbolPrefix)_typed_\(target)\n")
            try write(
                """
                __attribute__((always_inline)) static inline \(result) \(symbolPrefix)_typed_\(target)(
                    \((["Sp sp", "Pc pc", "Md md", "Ms ms"] + parameters).joined(separator: ", "))) {
                \(typed.finish())
                }

                """)
        }
        try write(emitter.finishContinuation(symbolPrefix: symbolPrefix))
        for target in typedCallees.sorted() { try write("#undef wk_typed_\(target)\n") }
        try write("#undef WK_STACK_END_OFFSET\n#undef WK_COUNT_ENTER\n#undef WK_COUNT_CALL\n")
        return (emitter.continuationCalls, emitter.usesContinuationMemory, emitter.usesContinuationUnreachable, emitter.usesContinuationIntegerTraps)
    }

    package func emitCatalogCandidate(
        _ index: Int, symbolPrefix: String, typedCallees: Set<UInt32> = [], bindLiterals: Bool = false,
        splitClosedResumes: Bool = false, to write: (String) throws -> Void
    ) throws -> ContinuationCatalogEntry {
        let (key, _, globals, literals) = try ContinuationCatalogKey.describe(module.functions[index], bindLiterals: bindLiterals)
        guard !bindLiterals || !literals.isEmpty else { throw AOTError("no integer literals to bind") }
        let (calls, usesMemory, usesUnreachable, usesIntegerTraps) = try emitContinuationFunction(
            index, typedCallees: typedCallees, symbolPrefix: symbolPrefix, bindLiterals: bindLiterals,
            splitClosedResumes: splitClosedResumes, to: write)
        let dependencies = try calls.map { site in
            switch site {
            case .indirect(let typeIndex, let arguments, let selector):
                let signature = try module.types.functionType(at: typeIndex)
                return try ContinuationCatalogEntry.Dependency(
                    parameters: signature.parameters.map(Self.cType), results: signature.results.map(Self.cType),
                    entryOffset: 0, arguments: arguments, typedBody: nil, selector: selector)
            case .direct(let call):
                let signature = signatures[Int(call.callee)]
                let typedBody =
                    call.isTyped
                    ? try ContinuationCatalogKey.describe(module.functions[Int(call.callee) - module.importedFunctionTypes.count]).key
                    : nil
                return try ContinuationCatalogEntry.Dependency(
                    parameters: signature.parameters.map(Self.cType),
                    results: signature.results.map(Self.cType),
                    entryOffset: call.calleeEntryOffset,
                    arguments: call.arguments,
                    typedBody: typedBody, selector: nil)
            }
        }
        let globalDependencies = try globals.map { index in
            let type = module.globals[Int(index)].type
            return try ContinuationCatalogEntry.GlobalDependency(
                type: Self.cType(type.valueType), mutable: type.mutability == .variable)
        }
        return ContinuationCatalogEntry(
            key: key, calls: dependencies, symbol: symbolPrefix, usesMemory: usesMemory ? true : nil,
            globals: globalDependencies.isEmpty ? nil : globalDependencies, usesUnreachable: usesUnreachable ? true : nil,
            usesIntegerTraps: usesIntegerTraps ? true : nil,
            literalCount: literals.isEmpty ? nil : literals.count,
            initializesLocals: calls.isEmpty && !key.locals.isEmpty ? true : nil)
    }

    func declarations(_ indices: some Sequence<Int>, to write: (String) throws -> Void) throws {
        for index in indices {
            try write("WK_LOCAL \(try Self.declaration(signatures[index], name: "wk_f\(index)"));\n")
        }
    }

    package func emitFunctions(
        _ indices: Range<Int>, speedFunctions: Set<Int>? = nil, to write: (String) throws -> Void
    ) throws {
        try write("#include \"module.h\"\n")
        var bodies: [String] = []
        var callees: Set<Int> = []
        for index in indices {
            let function = module.functions[index]
            let functionIndex = module.importedFunctionTypes.count + index
            do {
                var emitter = try CFunctionEmitter(module: self, function: function)
                var parser = ExpressionParser(code: function.code)
                while let visit = try parser.parse() { try visit(visitor: &emitter) }
                callees.formUnion(emitter.directCallees)
                callees.insert(functionIndex)
                let declaration = try Self.declaration(function.type, name: "wk_f\(functionIndex)")
                let attribute = speedFunctions?.contains(index) == false ? "__attribute__((minsize)) " : ""
                bodies.append("\(attribute)\(declaration) {\n" + emitter.finish() + "}\n")
            } catch {
                throw AOTError("function \(functionIndex): \(error)")
            }
        }
        try declarations(callees.sorted(), to: write)
        for body in bodies { try write(body) }
    }
}

struct AOTError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
