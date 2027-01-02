#if canImport(JavaScriptCore)

    import JavaScriptCore
    import WasmTypes

    /// A WebAssembly module compiled by a ``JSCEngine``. It keeps the engine alive.
    public final class JSCModule {
        let engine: JSCEngine
        let moduleObject: JSObjectRef
        let interface: JSCModuleInterface

        init(engine: JSCEngine, moduleObject: JSObjectRef, interface: JSCModuleInterface) {
            self.engine = engine
            self.moduleObject = moduleObject
            self.interface = interface
            JSValueProtect(engine.context, moduleObject)
        }

        deinit {
            JSValueUnprotect(engine.context, moduleObject)
        }

        /// Instantiates the module with `imports` and runs its start function.
        ///
        /// - Throws: ``JSCError`` when the module imports a table, a global, a tag or a function
        ///   with a reference or `v128` type, or when `imports` lacks one of the module's imports,
        ///   defines it with another kind or function type, or defines a memory of another engine or
        ///   outside the import's limits.
        ///   A trap in the start function throws ``JSCTrap``, an exception it raises throws
        ///   ``JSCGuestException``, and an error a host function throws propagates unchanged, also
        ///   when a guest `catch_all` caught it. An active data segment past the end of its memory
        ///   throws a trap of kind ``JSCTrap/Kind/outOfBoundsMemoryAccess``. An element segment past the
        ///   end of its table throws one of kind ``JSCTrap/Kind/outOfBoundsTableAccess``.
        public func instantiate(imports: JSCImports = JSCImports()) throws -> JSCInstance {
            // A temporary module must outlive the C call: `deinit` unprotects `moduleObject`.
            defer { withExtendedLifetime(self) {} }
            let instanceConstructor = try engine.intrinsic(.instance)
            let caller = JSCCaller()
            var retained: [AnyObject] = []
            let importObject = try engine.makeObject()
            let instanceObject = try engine.withProtected(importObject) { () throws -> JSObjectRef? in
                try defineImports(imports, in: importObject, caller: caller, retaining: &retained)
                return try engine.runGuest { exception in
                    JSObjectCallAsConstructor(
                        engine.context, instanceConstructor, 2, [moduleObject, importObject], exception)
                }.get()
            }
            guard let instanceObject else { throw JSCError(message: "WebAssembly.Instance returned null") }
            return try engine.withProtected(instanceObject) { () throws(JSCError) -> JSCInstance in
                let exports = try engine.objectProperty(named: "exports", of: instanceObject)
                return JSCInstance(
                    engine: engine, instanceObject: instanceObject, exports: exports, interface: interface,
                    caller: caller, retained: retained)
            }
        }

        /// Fills `importObject` as `{ module: { name: object } }`, the shape `new WebAssembly.Instance`
        /// reads.
        private func defineImports(
            _ imports: JSCImports, in importObject: JSObjectRef, caller: JSCCaller,
            retaining retained: inout [AnyObject]
        ) throws(JSCError) {
            var namespaces: [WasmName: JSObjectRef] = [:]
            for entry in interface.imports {
                switch entry.entity {
                case .table, .global, .tag:
                    throw JSCError(
                        message: "the import \(entry.quotedName) is a \(entry.entity.kind), which JSCImports cannot define")
                case .function(let type) where !type.crossesJSBoundary:
                    throw JSCError(
                        message: "the import \(entry.quotedName) has the type \(type), which cannot cross the JS boundary")
                case .function, .memory:
                    break
                }
                guard
                    let definition = imports.definitions[JSCImports.Name(module: entry.module, name: entry.name)]
                else {
                    throw JSCError(message: "the import \(entry.quotedName) has no definition")
                }
                let object: JSObjectRef
                switch (entry.entity, definition) {
                case (.function(let declared), .function(let type, let body)):
                    guard type == declared else {
                        throw JSCError(
                            message:
                                "the import \(entry.quotedName) declares the type \(declared), and its definition has \(type)")
                    }
                    let function = try JSCHostFunction(
                        engine: engine, module: entry.module, name: entry.name, type: type, caller: caller,
                        body: body)
                    retained.append(function)
                    object = function.callable
                case (.memory, .memory(let memory)):
                    guard memory.engine === engine else {
                        throw JSCError(
                            message: "the memory defined for the import \(entry.quotedName) belongs to another engine")
                    }
                    retained.append(memory)
                    object = memory.object
                default:
                    throw JSCError(
                        message:
                            "the import \(entry.quotedName) is a \(entry.entity.kind), and its definition is a \(definition.kind)")
                }
                let namespace: JSObjectRef
                if let existing = namespaces[WasmName(entry.module)] {
                    namespace = existing
                } else {
                    namespace = try engine.makeObject()
                    namespaces[WasmName(entry.module)] = namespace
                    try engine.setProperty(named: entry.module, of: importObject, to: namespace)
                }
                try engine.setProperty(named: entry.name, of: namespace, to: object)
            }
        }
    }

#endif
