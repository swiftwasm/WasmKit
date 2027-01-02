#if canImport(JavaScriptCore)

    import JavaScriptCore
    import WasmTypes

    /// A JavaScript callable for one of a module's function imports, backed by a Swift closure.
    ///
    /// Built from a class with `callAsFunction`: `JSObjectSetPrivate` fails on a function from
    /// `JSObjectMakeFunctionWithCallback`, and that callback then has no way to find its closure.
    final class JSCHostFunction {
        typealias Body = (JSCCaller, [Value]) throws -> [Value]

        let callable: JSObjectRef
        private let context: Context

        init(
            engine: JSCEngine, module: String, name: String, type: FunctionType, caller: JSCCaller,
            body: @escaping Body
        ) throws(JSCError) {
            // A separate box: the private data must exist before the object that points at it.
            let context = Context(engine: engine, module: module, name: name, type: type, caller: caller, body: body)
            guard
                let callable = JSObjectMake(
                    engine.context, try Self.callableClass(for: engine),
                    Unmanaged.passUnretained(context).toOpaque())
            else {
                throw JSCError(message: "could not create a callable for \(context.quotedName)")
            }
            self.context = context
            self.callable = callable
            JSValueProtect(engine.context, callable)
        }

        deinit {
            // The JS object can outlive `context` and points at it unretained.
            JSObjectSetPrivate(callable, nil)
            JSValueUnprotect(context.engine.context, callable)
        }

        private static func callableClass(for engine: JSCEngine) throws(JSCError) -> JSClassRef {
            if let existing = engine.hostFunctionClass { return existing }
            // `JSClassCreate` copies the class name.
            let created = try "WasmKitHostFunction".withCString { name throws(JSCError) -> JSClassRef in
                var definition = kJSClassDefinitionEmpty
                definition.className = name
                definition.callAsFunction = { context, function, _, argumentCount, arguments, exception in
                    guard let function, let raw = JSObjectGetPrivate(function) else {
                        exception?.pointee = context.map {
                            JSCEngine.makeError("a host function was called after its instance was released", in: $0)
                        }
                        return nil
                    }
                    return Unmanaged<Context>.fromOpaque(raw).takeUnretainedValue()
                        .call(argumentCount: argumentCount, arguments: arguments, exception: exception)
                }
                guard let created = JSClassCreate(&definition) else {
                    throw JSCError(message: "could not create the host-function class")
                }
                return created
            }
            engine.hostFunctionClass = created
            return created
        }

        private final class Context {
            let engine: JSCEngine
            let module: String
            let name: String
            let type: FunctionType
            let caller: JSCCaller
            let body: Body

            var quotedName: String { JSCModuleInterface.Import.quoted(module: module, name: name) }

            init(
                engine: JSCEngine, module: String, name: String, type: FunctionType, caller: JSCCaller,
                body: @escaping Body
            ) {
                self.engine = engine
                self.module = module
                self.name = name
                self.type = type
                self.caller = caller
                self.body = body
            }

            func call(
                argumentCount: Int,
                arguments: UnsafePointer<JSValueRef?>?,
                exception: UnsafeMutablePointer<JSValueRef?>?
            ) -> JSValueRef? {
                do {
                    var values: [Value] = []
                    values.reserveCapacity(type.parameters.count)
                    for (index, parameter) in type.parameters.enumerated() {
                        guard index < argumentCount, let argument = arguments?[index] else {
                            throw JSCError(
                                message:
                                    "\(quotedName) was called with \(argumentCount) arguments, not "
                                    + "\(type.parameters.count)")
                        }
                        values.append(try engine.decode(argument, as: parameter))
                    }
                    return try encode(try body(caller, values))
                } catch {
                    engine.stashHostError(error)
                    exception?.pointee = JSCEngine.makeError("\(quotedName): \(error)", in: engine.context)
                    return nil
                }
            }

            private func encode(_ results: [Value]) throws(JSCError) -> JSValueRef? {
                // JSC coerces silently: a missing `i32` result reaches the guest as 0, and 1.5 as 1.
                guard results.count == type.results.count else {
                    throw JSCError(
                        message: "\(quotedName) returned \(results.count) results, not \(type.results.count)")
                }
                for (result, declared) in zip(results, type.results) {
                    guard result.matches(declared) else {
                        throw JSCError(
                            message: "\(quotedName) returned \(result) where \(declared) was declared")
                    }
                }
                switch results.count {
                case 0:
                    return JSValueMakeUndefined(engine.context)
                case 1:
                    return try engine.encode(results[0])
                default:
                    var exception: JSValueRef?
                    let array = try engine.withEncoded(results) {
                        JSObjectMakeArray(engine.context, $0.count, $0.baseAddress, &exception)
                    }
                    try engine.throwIfNeeded(exception)
                    guard let array else {
                        throw JSCError(message: "could not build \(quotedName)'s result array")
                    }
                    return array
                }
            }
        }
    }

#endif
