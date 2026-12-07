#if canImport(JavaScriptCore)

    import JavaScriptCore
    import WasmTypes

    package struct JSCInstance: ~Copyable {
        let engine: JSCEngine
        let instance: JSObjectRef
        let exports: JSObjectRef

        init(engine: JSCEngine, instance: JSObjectRef, exports: JSObjectRef) {
            self.engine = engine
            self.instance = instance
            self.exports = exports
            JSValueProtect(engine.context, instance)
            JSValueProtect(engine.context, exports)
        }

        deinit {
            JSValueUnprotect(engine.context, exports)
            JSValueUnprotect(engine.context, instance)
        }

        package borrowing func invoke(
            _ name: String,
            _ arguments: [Value],
            results: [ValueType]
        ) throws -> [Value] {
            let function = try engine.objectProperty(named: name, of: exports)
            // Protect each argument as soon as it exists: the collector does not scan this array,
            // and an i64 can be a heap BigInt.
            var jsArguments: [JSValueRef?] = []
            jsArguments.reserveCapacity(arguments.count)
            defer {
                for argument in jsArguments {
                    if let argument { JSValueUnprotect(engine.context, argument) }
                }
            }
            for argument in arguments {
                let encoded = try engine.encode(argument)
                JSValueProtect(engine.context, encoded)
                jsArguments.append(encoded)
            }
            var exception: JSValueRef?
            let result = jsArguments.withUnsafeBufferPointer { buffer in
                JSObjectCallAsFunction(
                    engine.context, function, nil, buffer.count,
                    buffer.isEmpty ? nil : buffer.baseAddress, &exception
                )
            }
            if let exception { try engine.throwRaised(exception) }
            guard let result else { throw JSCError(message: "call to '\(name)' returned null") }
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
                return try results.enumerated().map { index, type in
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

#endif
