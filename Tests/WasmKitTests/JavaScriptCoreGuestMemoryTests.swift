#if JavaScriptCoreBackend && canImport(JavaScriptCore)

    import Testing
    import WAT
    import WasmParser

    @_spi(Fuzzing) @testable import WasmKit

    @Suite
    struct JavaScriptCoreGuestMemoryTests {

        @Test
        func unexportedMemoryLeavesInstanceUsable() throws {
            let instance = try instantiateJSC(
                """
                (module
                  (memory 1)
                  (func (export "answer") (result i32) (i32.const 42))
                )
                """)
            #expect(instance.exports[memory: "memory"] == nil)
            let answer = try #require(instance.exports[function: "answer"])
            #expect(try answer() == [.i32(42)])
        }

        @Test
        func definedMemoryHoldsNoWasmKitBytes() throws {
            let instance = try instantiateJSC(
                #"""
                (module
                  (memory 1)
                  (data (i32.const 65535) "\2a")
                  (func (export "last") (result i32) (i32.load8_u (i32.const 65535)))
                )
                """#)
            let last = try #require(instance.exports[function: "last"])
            #expect(try last() == [.i32(0x2a)])
            let memory = instance.handle.withValue { $0.memories[0] }
            #expect(memory.withValue { $0.data.count } == 0)
        }

        @Test(arguments: [#"(memory 1) (data (i32.const 65535) "\2a")"#, #"(memory 0) (data (i32.const 0) "")"#])
        func dataSegmentInsideInitialSizeInstantiates(fields: String) throws {
            _ = try instantiateJSC("(module \(fields))")
        }

        @Test(arguments: [#"(memory 1) (data (i32.const 65535) "\2a\2a")"#, #"(memory 0) (data (i32.const 1) "")"#])
        func dataSegmentPastInitialSizeTraps(fields: String) throws {
            let trap = try #require(throws: Trap.self) { try instantiateJSC("(module \(fields))") }
            #expect(trap.reason.description == "out of bounds memory access")
        }

        @Test
        func resourceLimiterRefusesInitialSizeOfDefinedMemory() throws {
            final class OnePageLimiter: ResourceLimiter {
                func limitMemoryGrowth(to desired: Int) throws -> Bool { desired <= 65536 }
            }
            let store = makeJavaScriptCoreStore()
            store.resourceLimiter = OnePageLimiter()
            _ = try instantiateWat("(module (memory 1))", in: store)
            let trap = try #require(throws: Trap.self) { try instantiateWat("(module (memory 2))", in: store) }
            #expect(trap.reason.description == "initial memory size exceeds the resource limit: 131072 bytes")
        }

        /// `more than one memory` is JavaScriptCore's wording.
        @Test
        func multiMemoryModuleIsRefusedByJavaScriptCore() throws {
            let features = WasmFeatureSet.default.union(.multiMemory)
            let engine = Engine(
                configuration: EngineConfiguration(
                    features: features, executionBackend: .javaScriptCore))
            let module = try parseWasm(
                bytes: wat2wasm("(module (memory 1) (memory 1))", features: features),
                engine: engine, features: features
            )
            #expect {
                try module.instantiate(store: Store(engine: engine))
            } throws: { error in
                String(describing: error).contains("more than one memory")
            }
        }
    }

#endif
