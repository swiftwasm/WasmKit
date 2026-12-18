#if canImport(JavaScriptCore)

    import JavaScriptCore
    @_exported import WasmTypes

    /// A JavaScriptCore virtual machine that compiles and runs WebAssembly modules.
    ///
    /// The modules, instances and memories of one engine share a JavaScript context. Two engines
    /// share nothing.
    ///
    /// The `WasmKitJSC` module is empty where JavaScriptCore is unavailable, and `canImport(WasmKitJSC)`
    /// is still true there. Guard uses of it with `canImport(JavaScriptCore)`.
    ///
    /// The JS boundary turns a NaN argument or result of a guest or host function into the positive
    /// quiet NaN: `0x7FC00000` for an `f32`, `0x7FF8000000000000` for an `f64`.
    public final class JSCEngine {
        let context: JSGlobalContextRef
        let global: JSObjectRef

        var pendingHostError: (any Error)?
        // `JSCHostFunction` creates the class on first use. Not a static: `JSClassRef` is not `Sendable`.
        var hostFunctionClass: JSClassRef?

        /// A JS constructor the engine calls or classifies exceptions with.
        enum Intrinsic: Hashable {
            case module, instance, uint8Array, runtimeError, rangeError, exception

            var path: [String] {
                switch self {
                case .module: ["WebAssembly", "Module"]
                case .instance: ["WebAssembly", "Instance"]
                case .uint8Array: ["Uint8Array"]
                case .runtimeError: ["WebAssembly", "RuntimeError"]
                case .rangeError: ["RangeError"]
                case .exception: ["WebAssembly", "Exception"]
                }
            }
        }

        private var intrinsics: [Intrinsic: JSObjectRef] = [:]

        public init() throws(JSCError) {
            guard let context = JSGlobalContextCreate(nil) else {
                throw JSCError(message: "could not create a JavaScriptCore context")
            }
            guard let global = JSContextGetGlobalObject(context) else {
                JSGlobalContextRelease(context)
                throw JSCError(message: "JavaScriptCore context has no global object")
            }
            self.context = context
            self.global = global
        }

        deinit {
            if let hostFunctionClass { JSClassRelease(hostFunctionClass) }
            for constructor in intrinsics.values { JSValueUnprotect(context, constructor) }
            JSGlobalContextRelease(context)
        }

        func intrinsic(_ kind: Intrinsic) throws(JSCError) -> JSObjectRef {
            if let constructor = intrinsics[kind] { return constructor }
            var constructor = global
            for name in kind.path { constructor = try objectProperty(named: name, of: constructor) }
            JSValueProtect(context, constructor)
            intrinsics[kind] = constructor
            return constructor
        }

        public func compile(bytes: [UInt8]) throws(JSCError) -> JSCModule {
            try compile(bytes: bytes[...])
        }

        public func compile(bytes: ArraySlice<UInt8>) throws(JSCError) -> JSCModule {
            // A temporary engine must outlive the C calls below: `deinit` releases `context`.
            defer { withExtendedLifetime(self) {} }
            guard !bytes.isEmpty else {
                throw JSCError(message: "cannot compile an empty module")
            }
            let moduleConstructor = try intrinsic(.module)

            var exception: JSValueRef?
            // Not `JSObjectMakeTypedArrayWithBytesNoCopy`: the JS object outlives `bytes`.
            let byteArray = JSObjectMakeTypedArray(
                context, kJSTypedArrayTypeUint8Array, bytes.count, &exception
            )
            try throwIfNeeded(exception)
            guard let byteArray else {
                throw JSCError(message: "could not allocate a \(bytes.count)-byte typed array")
            }
            let result = try withProtected(byteArray) { () throws(JSCError) -> JSObjectRef? in
                let destination = JSObjectGetTypedArrayBytesPtr(context, byteArray, &exception)
                try throwIfNeeded(exception)
                guard let destination else {
                    throw JSCError(message: "typed array has no backing store")
                }
                bytes.withUnsafeBufferPointer { source in
                    destination.copyMemory(from: source.baseAddress!, byteCount: source.count)
                }
                let result = JSObjectCallAsConstructor(context, moduleConstructor, 1, [byteArray], &exception)
                try throwIfNeeded(exception)
                return result
            }
            guard let result else { throw JSCError(message: "WebAssembly.Module returned null") }
            return JSCModule(engine: self, moduleObject: result, interface: try JSCModuleInterface(parsing: bytes))
        }
    }

#endif
