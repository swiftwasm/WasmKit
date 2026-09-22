import WasmParser

extension Module {
    /// Validates the module and every function body, the way `wasmkit aot` needs before it
    /// compiles bodies that the runtime will then never see.
    ///
    /// The interpreter's translator is also its validator, and it validates a body only when the
    /// function is first called. This translates all of them against a throw-away instance whose
    /// imports are placeholders of the declared types; element and data segments are not applied
    /// and the start function does not run.
    @_spi(AOT)
    public func validateAllFunctionBodies() throws {
        try ModuleValidator(module: self).validate()
        let engine = Engine(configuration: EngineConfiguration(features: features))
        let store = Store(engine: engine)
        var imports = Imports()
        for entry in self.imports {
            switch entry.descriptor {
            case .function(let typeIndex):
                let type = try Self.resolveType(typeIndex, typeSection: types)
                imports.define(entry, .function(Function(store: store, type: type) { _, _ in throw Trap(.unreachable) }))
            case .table(let type):
                imports.define(entry, .table(try Table(store: store, type: type)))
            case .memory(let type):
                imports.define(entry, .memory(try Memory(store: store, type: type)))
            case .global(let type):
                imports.define(entry, .global(try Global(store: store, type: type, value: Self.placeholderValue(of: type.valueType))))
            case .tag(let typeIndex):
                let type = try Self.resolveType(typeIndex, typeSection: types)
                imports.define(entry, .tag(Tag(store: store, type: type)))
            }
        }
        let instance = try store.allocator.allocate(
            module: self, engine: engine, resourceLimiter: store.resourceLimiter,
            imports: imports, isDebuggable: false
        )
        // Translate without installing the result, which a build without the interpreter
        // could not run anyway.
        let storeRef = StoreRef(store)
        for function in instance.functions where function.isWasm {
            guard case .uncompiled(let code) = function.wasm.code else { continue }
            _ = try function.wasm.withValue { try $0.translate(store: storeRef, code: code) }
        }
    }

    private static func placeholderValue(of type: ValueType) -> Value {
        switch type {
        case .i32: return .i32(0)
        case .i64: return .i64(0)
        case .f32: return .f32(0)
        case .f64: return .f64(0)
        case .v128: return .v128(V128(bytes: Array(repeating: 0, count: V128.byteCount)))
        case .ref(let referenceType):
            switch referenceType.heapType {
            case .abstract(.externRef): return .ref(.extern(nil))
            case .abstract(.exnRef): return .ref(.exception(nil))
            default: return .ref(.function(nil))
            }
        }
    }
}
