#if canImport(JavaScriptCore)

    import Testing
    import WasmKitJSC

    @Suite
    struct JSCEngineTests {

        @Test
        func refusesEmptyModule() throws {
            let engine = try JSCEngine()
            let error = #expect(throws: JSCError.self) { try engine.compile(bytes: []) }
            #expect(error?.message == "cannot compile an empty module")
        }

        @Test
        func reportsMalformedModule() throws {
            let engine = try JSCEngine()
            let error = #expect(throws: JSCError.self) {
                try engine.compile(bytes: [0x00, 0x61, 0x73, 0x6D, 0xFF])
            }
            #expect(error?.message.contains("WebAssembly.Module doesn't parse") == true)
        }

        @Test
        func compilesSliceWithOffset() throws {
            let module = try TestSupport.wasm(#"(module (func (export "one") (result i32) (i32.const 1)))"#)
            let padded = [0xFF, 0xFE] + module
            let instance = try JSCEngine().compile(bytes: padded[2...]).instantiate()
            #expect(try instance.invoke("one") == [.i32(1)])
        }

        @Test
        func constructorsLookedUpOnce() throws {
            let engine = try JSCEngine()
            #expect(
                TestSupport.exception(
                    raisedBy: """
                        globalThis.lookups = 0;
                        for (const [owner, name] of [[WebAssembly, "Module"], [WebAssembly, "Instance"], [globalThis, "Uint8Array"]]) {
                          const original = owner[name];
                          Object.defineProperty(owner, name, { get() { lookups++; return original; } });
                        }
                        """, in: engine) == nil)
            let bytes = try TestSupport.wasm(#"(module (memory (export "memory") 1))"#)
            _ = try engine.compile(bytes: bytes).instantiate()
            let module = try engine.compile(bytes: bytes)
            for _ in 0..<2 {
                let memory = try #require(try module.instantiate().memory(named: "memory"))
                try memory.withUnsafeMutableBufferPointer(offset: 0, count: 1) { _ in }
                try memory.withUnsafeMutableBufferPointer(offset: 0, count: 1) { _ in }
            }
            #expect(TestSupport.number(of: "lookups", in: engine) == 3)
        }

        @Test
        func instantiatesEmptyModule() throws {
            let engine = try JSCEngine()
            let module = try engine.compile(bytes: [0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00])
            _ = try module.instantiate()
        }
    }

#endif
