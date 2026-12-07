#if canImport(JavaScriptCore)

    import JavaScriptCore

    /// A JavaScriptCore global context that compiles and runs WebAssembly modules.
    package final class JSCEngine {
        let group: JSCContextGroup
        let context: JSGlobalContextRef
        let global: JSObjectRef

        private var runtimeErrorConstructor: JSObjectRef?
        private var rangeErrorConstructor: JSObjectRef?

        package init(group: JSCContextGroup) throws(JSCError) {
            guard let context = JSGlobalContextCreateInGroup(group.group, nil) else {
                throw JSCError(message: "could not create a JavaScriptCore context")
            }
            guard let global = JSContextGetGlobalObject(context) else {
                JSGlobalContextRelease(context)
                throw JSCError(message: "JavaScriptCore context has no global object")
            }
            self.group = group
            self.context = context
            self.global = global
        }

        deinit {
            if let runtimeErrorConstructor { JSValueUnprotect(context, runtimeErrorConstructor) }
            if let rangeErrorConstructor { JSValueUnprotect(context, rangeErrorConstructor) }
            JSGlobalContextRelease(context)
        }

        package func compile(wasm bytes: ArraySlice<UInt8>) throws(JSCError) -> JSCModule {
            guard !bytes.isEmpty else {
                throw JSCError(message: "cannot compile an empty module")
            }
            let webAssembly = try objectProperty(named: "WebAssembly", of: global)
            let moduleConstructor = try objectProperty(named: "Module", of: webAssembly)

            var exception: JSValueRef?
            // `JSObjectMakeTypedArrayWithBytesNoCopy` would need `bytes` to outlive the typed array.
            let byteArray = JSObjectMakeTypedArray(
                context, kJSTypedArrayTypeUint8Array, bytes.count, &exception
            )
            try throwIfNeeded(exception)
            guard let byteArray else {
                throw JSCError(message: "could not allocate a \(bytes.count)-byte typed array")
            }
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
            guard let result else { throw JSCError(message: "WebAssembly.Module returned null") }
            return JSCModule(engine: self, module: result)
        }

        func objectProperty(named name: String, of object: JSObjectRef) throws(JSCError) -> JSObjectRef {
            let key = try JSCEngine.makeKey(name)
            defer { JSStringRelease(key) }
            return try objectProperty(named: key, of: object)
        }

        func property(named name: String, of object: JSObjectRef) throws(JSCError) -> JSValueRef {
            let key = try JSCEngine.makeKey(name)
            defer { JSStringRelease(key) }
            return try property(named: key, of: object)
        }

        /// Returns a `JSStringRef` for `name`. The caller releases it.
        static func makeKey(_ name: String) throws(JSCError) -> JSStringRef {
            guard let key = JSStringCreateWithUTF8CString(name) else {
                throw JSCError(message: "could not create the key '\(name)'")
            }
            return key
        }

        func property(named key: JSStringRef, of object: JSObjectRef) throws(JSCError) -> JSValueRef {
            var exception: JSValueRef?
            let value = JSObjectGetProperty(context, object, key, &exception)
            try throwIfNeeded(exception)
            guard let value, !JSValueIsUndefined(context, value) else {
                throw JSCError(message: "no property '\(JSCEngine.text(of: key))'")
            }
            return value
        }

        func objectProperty(named key: JSStringRef, of object: JSObjectRef) throws(JSCError) -> JSObjectRef {
            let value = try property(named: key, of: object)
            var exception: JSValueRef?
            let result = JSValueToObject(context, value, &exception)
            try throwIfNeeded(exception)
            guard let result else {
                throw JSCError(message: "'\(JSCEngine.text(of: key))' is not an object")
            }
            return result
        }

        static func text(of key: JSStringRef) -> String {
            guard let chars = JSStringGetCharactersPtr(key) else { return "<unprintable>" }
            return String(
                decoding: UnsafeBufferPointer(start: chars, count: JSStringGetLength(key)),
                as: UTF16.self)
        }

        func throwIfNeeded(_ exception: JSValueRef?) throws(JSCError) {
            guard let exception else { return }
            throw JSCError(message: describe(exception))
        }

        func describe(_ value: JSValueRef) -> String {
            guard let string = JSValueToStringCopy(context, value, nil) else { return "<unprintable>" }
            defer { JSStringRelease(string) }
            return JSCEngine.text(of: string)
        }

        /// Returns the guest trap `exception` reports, or nil when it reports none.
        ///
        /// A guest `throw` arrives as a `WebAssembly.Exception` and is not a trap.
        func trap(from exception: JSValueRef) -> JSCTrap? {
            guard let object = JSValueToObject(context, exception, nil) else { return nil }
            let isRuntimeError = isInstance(exception, of: &runtimeErrorConstructor) { global in
                try self.objectProperty(
                    named: "RuntimeError", of: self.objectProperty(named: "WebAssembly", of: global))
            }
            if isRuntimeError {
                let message = message(of: object)
                return JSCTrap(message: message) ?? .other(message)
            }
            // Stack exhaustion is the one trap JavaScriptCore raises outside `WebAssembly.RuntimeError`.
            let isRangeError = isInstance(exception, of: &rangeErrorConstructor) { global in
                try self.objectProperty(named: "RangeError", of: global)
            }
            if isRangeError, message(of: object).hasPrefix("Maximum call stack size exceeded") {
                return .stackOverflow
            }
            return nil
        }

        func throwRaised(_ exception: JSValueRef) throws -> Never {
            if let trap = trap(from: exception) { throw trap }
            throw JSCError(message: describe(exception))
        }

        private func message(of object: JSObjectRef) -> String {
            guard let value = try? property(named: "message", of: object) else { return "" }
            return describe(value)
        }

        private func isInstance(
            _ value: JSValueRef,
            of cache: inout JSObjectRef?,
            _ resolve: (JSObjectRef) throws -> JSObjectRef
        ) -> Bool {
            if cache == nil {
                guard let resolved = try? resolve(global) else { return false }
                JSValueProtect(context, resolved)
                cache = resolved
            }
            guard let constructor = cache else { return false }
            return JSValueIsInstanceOfConstructor(context, value, constructor, nil)
        }
    }

#endif
