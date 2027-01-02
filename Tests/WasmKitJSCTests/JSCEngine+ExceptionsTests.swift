#if canImport(JavaScriptCore)

    import JavaScriptCore
    import Testing

    @testable import WasmKitJSC

    @Suite
    struct JSCEngineExceptionsTests {

        @Test
        func unrelatedRangeError() throws {
            let engine = try JSCEngine()
            #expect(try engine.trap(from: raise("new RangeError('array too long')", in: engine)) == nil)
            #expect(
                try engine.trap(from: raise("new RangeError('Division by zero')", in: engine)) == nil,
                "a RangeError is a trap only with the stack-overflow text")
            #expect(
                try engine.trap(from: raise("new RangeError()", in: engine)) == nil,
                "an empty message must not pass the stack-overflow prefix test")
        }

        @Test
        func emptyExceptionText() throws {
            let engine = try JSCEngine()
            #expect(engine.describe(try raise("''", in: engine)) == "")
        }

        @Test
        func unresolvedRuntimeError() throws {
            let engine = try JSCEngine()
            let module = try TestSupport.wasm(#"(module (func (export "unreachable") (unreachable)))"#)
            let instance = try engine.compile(bytes: module).instantiate()
            #expect(TestSupport.exception(raisedBy: "delete WebAssembly.RuntimeError;", in: engine) == nil)
            let error = #expect(throws: JSCError.self) { try instance.invoke("unreachable") }
            #expect(
                error?.message
                    == "could not classify 'RuntimeError: Unreachable code should not be executed': no property 'RuntimeError'")
        }

        private func raise(_ expression: String, in engine: JSCEngine) throws -> JSValueRef {
            try #require(TestSupport.exception(raisedBy: "throw \(expression);", in: engine))
        }
    }

#endif
