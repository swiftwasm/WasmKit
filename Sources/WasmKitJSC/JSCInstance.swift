#if canImport(JavaScriptCore)

    import JavaScriptCore
    import WasmTypes

    /// A WebAssembly instance of a ``JSCModule``. It keeps the engine alive.
    public final class JSCInstance {
        let engine: JSCEngine
        let instanceObject: JSObjectRef
        let exports: JSObjectRef
        let interface: JSCModuleInterface
        /// The host functions and memories behind the instance's imports. A host function's JS
        /// object does not retain its closure.
        let retained: [AnyObject]
        private var callables: [WasmName: Callable] = [:]
        private var memories: [WasmName: JSCMemory] = [:]

        init(
            engine: JSCEngine, instanceObject: JSObjectRef, exports: JSObjectRef,
            interface: JSCModuleInterface, caller: JSCCaller, retained: [AnyObject]
        ) {
            self.engine = engine
            self.instanceObject = instanceObject
            self.exports = exports
            self.interface = interface
            self.retained = retained
            JSValueProtect(engine.context, instanceObject)
            JSValueProtect(engine.context, exports)
            caller.instance = self
        }

        private struct Callable {
            let type: FunctionType
            let function: JSObjectRef
        }

        deinit {
            for callable in callables.values { JSValueUnprotect(engine.context, callable.function) }
            JSValueUnprotect(engine.context, exports)
            JSValueUnprotect(engine.context, instanceObject)
        }

        /// The type of the function the instance exports as `name`, or nil when it exports no
        /// function under that name.
        public func exportedFunctionType(named name: String) -> FunctionType? {
            guard case .function(let type) = interface.exports[WasmName(name)] else { return nil }
            return type
        }

        /// Calls the function the instance exports as `name` and returns its results.
        ///
        /// - Throws: ``JSCError`` when the instance exports no function as `name`, when its type has
        ///   a reference or `v128` parameter or result, or when `arguments` do not match its
        ///   parameter types. A trap throws ``JSCTrap``, a guest exception throws
        ///   ``JSCGuestException``, and an error a host function throws propagates unchanged, also
        ///   when a guest `catch_all` caught it.
        @discardableResult
        public func invoke(_ name: String, _ arguments: [Value] = []) throws -> [Value] {
            // A temporary instance must outlive the C calls below: `deinit` frees the host functions
            // in `retained`.
            defer { withExtendedLifetime(self) {} }
            let callable = try callable(named: name)
            let type = callable.type
            guard arguments.count == type.parameters.count,
                zip(arguments, type.parameters).allSatisfy({ $0.matches($1) })
            else {
                throw JSCError(message: "'\(name.asciiEscaped)' takes \(type.parameters), not \(arguments)")
            }
            let results = type.results
            let result = try engine.withEncoded(arguments) { buffer in
                engine.runGuest { exception in
                    JSObjectCallAsFunction(
                        engine.context, callable.function, nil, buffer.count,
                        buffer.isEmpty ? nil : buffer.baseAddress, exception
                    )
                }
            }.get()
            guard let result else { throw JSCError(message: "call to '\(name.asciiEscaped)' returned null") }
            switch results.count {
            case 0:
                return []
            case 1:
                return [try engine.decode(result, as: results[0])]
            default:
                var objectException: JSValueRef?
                let array = JSValueToObject(engine.context, result, &objectException)
                try engine.throwIfNeeded(objectException)
                guard let array else {
                    throw JSCError(message: "multi-value result was not an object")
                }
                return try engine.withProtected(array) { () throws(JSCError) -> [Value] in
                    try results.enumerated().map { index, type throws(JSCError) -> Value in
                        var elementException: JSValueRef?
                        let element = JSObjectGetPropertyAtIndex(
                            engine.context, array, UInt32(index), &elementException
                        )
                        try engine.throwIfNeeded(elementException)
                        guard let element else {
                            throw JSCError(message: "missing result \(index)")
                        }
                        return try engine.decode(element, as: type)
                    }
                }
            }
        }

        private func callable(named name: String) throws(JSCError) -> Callable {
            if let callable = callables[WasmName(name)] { return callable }
            guard let type = exportedFunctionType(named: name) else {
                throw JSCError(message: "no function is exported as '\(name.asciiEscaped)'")
            }
            guard type.crossesJSBoundary else {
                throw JSCError(message: "'\(name.asciiEscaped)' has the type \(type), which cannot cross the JS boundary")
            }
            let function = try engine.objectProperty(named: name, of: exports)
            JSValueProtect(engine.context, function)
            let callable = Callable(type: type, function: function)
            callables[WasmName(name)] = callable
            return callable
        }

        /// The memory the instance exports as `name`, or nil when it exports no memory under that
        /// name.
        public func memory(named name: String) throws(JSCError) -> JSCMemory? {
            // A temporary instance must outlive the property read: `deinit` unprotects `exports`.
            defer { withExtendedLifetime(self) {} }
            if let memory = memories[WasmName(name)] { return memory }
            let memory = try JSCMemory(exportedAs: name, from: exports, of: interface, engine: engine)
            memories[WasmName(name)] = memory
            return memory
        }
    }

#endif
