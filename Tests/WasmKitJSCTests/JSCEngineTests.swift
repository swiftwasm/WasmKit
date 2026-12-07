#if canImport(JavaScriptCore)

    import Testing
    import WasmKitJSC

    @Suite
    struct JSCEngineTests {

        // `_ =`: a closure cannot return the `~Copyable` `JSCModule`.
        @Test
        func refusesEmptyModule() throws {
            let engine = try JSCEngine(group: JSCContextGroup())
            let error = #expect(throws: JSCError.self) { _ = try engine.compile(wasm: []) }
            #expect(error?.message == "cannot compile an empty module")
        }

        @Test
        func reportsMalformedModule() throws {
            let engine = try JSCEngine(group: JSCContextGroup())
            let error = #expect(throws: JSCError.self) {
                _ = try engine.compile(wasm: [0x00, 0x61, 0x73, 0x6D, 0xFF])
            }
            #expect(error?.message.contains("WebAssembly.Module doesn't parse") == true)
        }

        @Test
        func compilesAndInstantiatesWithoutWasmKit() throws {
            let engine = try JSCEngine(group: JSCContextGroup())
            let module = try engine.compile(wasm: [
                0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
            ])
            _ = try module.instantiate()
        }
    }

#endif
