#if canImport(JavaScriptCore)

    import JavaScriptCore
    import Testing

    @testable import WasmKitJSC

    @Suite
    struct JSCHostFunctionLifetimeTests {

        @Test
        func staleCallableRaises() throws {
            let engine = try JSCEngine()
            let type = FunctionType(parameters: [], results: [.i32])
            var function: JSCHostFunction? = try JSCHostFunction(
                engine: engine, module: "host", name: "f", type: type, caller: JSCCaller()
            ) { _, _ in [.i32(1)] }
            let callable = try #require(function).callable
            JSValueProtect(engine.context, callable)
            defer { JSValueUnprotect(engine.context, callable) }

            var liveException: JSValueRef?
            let live = withExtendedLifetime(function) {
                JSObjectCallAsFunction(engine.context, callable, nil, 0, nil, &liveException)
            }
            #expect(liveException == nil)
            #expect(live.map { JSValueToNumber(engine.context, $0, nil) } == 1)

            function = nil
            var staleException: JSValueRef?
            let stale = JSObjectCallAsFunction(engine.context, callable, nil, 0, nil, &staleException)
            #expect(stale == nil)
            let message = try #require(staleException.map { engine.describe($0) })
            #expect(message == "Error: a host function was called after its instance was released")
        }
    }

#endif
