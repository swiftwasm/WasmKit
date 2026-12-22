#if canImport(JavaScriptCore)

    import JavaScriptCore

    extension JSCEngine {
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

        func setProperty(named name: String, of object: JSObjectRef, to value: JSValueRef?) throws(JSCError) {
            let key = try JSCEngine.makeKey(name)
            defer { JSStringRelease(key) }
            try setProperty(named: key, of: object, to: value)
        }

        /// A `JSStringRef` for `name`, U+0000 included. The caller releases it.
        static func makeKey(_ name: String) throws(JSCError) -> JSStringRef {
            let units = Array(name.utf16)
            guard let key = units.withUnsafeBufferPointer({ JSStringCreateWithCharacters($0.baseAddress, $0.count) })
            else {
                throw JSCError(message: "could not create the key '\(name.asciiEscaped)'")
            }
            return key
        }

        /// An object with a null prototype: every name set on it, `__proto__` included, is an own
        /// property.
        func makeObject() throws(JSCError) -> JSObjectRef {
            guard let object = JSObjectMake(context, nil, nil) else {
                throw JSCError(message: "could not create an object")
            }
            JSObjectSetPrototype(context, object, JSValueMakeNull(context))
            return object
        }

        func property(named key: JSStringRef, of object: JSObjectRef) throws(JSCError) -> JSValueRef {
            var exception: JSValueRef?
            let value = JSObjectGetProperty(context, object, key, &exception)
            try throwIfNeeded(exception)
            guard let value, !JSValueIsUndefined(context, value) else {
                throw JSCError(message: "no property '\(JSCEngine.text(of: key).asciiEscaped)'")
            }
            return value
        }

        func setProperty(
            named key: JSStringRef, of object: JSObjectRef, to value: JSValueRef?
        ) throws(JSCError) {
            guard let value else {
                throw JSCError(message: "no value for property '\(JSCEngine.text(of: key).asciiEscaped)'")
            }
            var exception: JSValueRef?
            JSObjectSetProperty(context, object, key, value, 0, &exception)
            try throwIfNeeded(exception)
        }

        func objectProperty(named key: JSStringRef, of object: JSObjectRef) throws(JSCError) -> JSObjectRef {
            let value = try property(named: key, of: object)
            var exception: JSValueRef?
            let result = JSValueToObject(context, value, &exception)
            try throwIfNeeded(exception)
            guard let result else {
                throw JSCError(message: "'\(JSCEngine.text(of: key).asciiEscaped)' is not an object")
            }
            return result
        }

        static func text(of key: JSStringRef) -> String {
            guard let chars = JSStringGetCharactersPtr(key) else { return "<unprintable>" }
            return String(
                decoding: UnsafeBufferPointer(start: chars, count: JSStringGetLength(key)),
                as: UTF16.self)
        }
    }

#endif
