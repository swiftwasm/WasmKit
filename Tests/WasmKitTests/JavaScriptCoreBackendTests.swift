#if JavaScriptCoreBackend && canImport(JavaScriptCore)

    import Testing
    import WAT

    @testable import WasmKit

    @Suite
    struct JavaScriptCoreBackendTests {

        private func javaScriptCoreState(of instance: Instance) -> JavaScriptCoreState? {
            instance.handle.withValue { $0.javaScriptCoreState }
        }

        @Test
        func exportedFunctionReturnsItsResult() throws {
            let instance = try instantiateJSC(
                """
                (module
                    (func (export "answer") (result i32) (i32.const 42))
                )
                """)
            _ = try #require(javaScriptCoreState(of: instance))
            let answer = try #require(instance.exports[function: "answer"])
            #expect(try answer() == [.i32(42)])
            answer.handle.wasm.withValue { entity in
                guard case .uncompiled = entity.code else {
                    Issue.record("the interpreter compiled this function, so JSC did not run it")
                    return
                }
            }
        }

        @Test
        func argumentsAndResultsRoundTrip() throws {
            let instance = try instantiateJSC(
                """
                (module
                    (func (export "add") (param i32 i32) (result i32)
                        (i32.add (local.get 0) (local.get 1)))
                )
                """)
            let add = try #require(instance.exports[function: "add"])
            #expect(try add([.i32(20), .i32(22)]) == [.i32(42)])
            #expect(try add([.i32(UInt32(bitPattern: -1)), .i32(1)]) == [.i32(0)])
        }

        @Test
        func i64RoundTripsThroughBigInt() throws {
            let instance = try instantiateJSC(
                """
                (module
                    (func (export "echo") (param i64) (result i64) (local.get 0))
                )
                """)
            let echo = try #require(instance.exports[function: "echo"])
            #expect(try echo([.i64(42)]) == [.i64(42)])
            #expect(try echo([.i64(UInt64.max)]) == [.i64(UInt64.max)])
            #expect(try echo([.i64(UInt64(bitPattern: Int64.min))]) == [.i64(UInt64(bitPattern: Int64.min))])
        }

        // Values above the int32 range make each argument a heap BigInt.
        @Test
        func multipleI64ArgumentsRoundTrip() throws {
            let instance = try instantiateJSC(
                """
                (module
                    (func (export "sum") (param i64 i64) (result i64)
                        (i64.add (local.get 0) (local.get 1)))
                )
                """)
            let sum = try #require(instance.exports[function: "sum"])
            var mismatches = 0
            for iteration in 0..<20_000 {
                let a = UInt64(iteration) &+ 0x0FFF_FFFF_FFFF_FFFF
                let b = UInt64(iteration) &+ 0x2000_0000_0000_0000
                if try sum([.i64(a), .i64(b)]) != [.i64(a &+ b)] { mismatches += 1 }
            }
            #expect(mismatches == 0)
        }

        @Test
        func f64RoundTripsThroughNumber() throws {
            let instance = try instantiateJSC(
                """
                (module
                    (func (export "echo") (param f64) (result f64) (local.get 0))
                )
                """)
            let echo = try #require(instance.exports[function: "echo"])
            #expect(try echo([.f64(Double(0.5).bitPattern)]) == [.f64(Double(0.5).bitPattern)])
            #expect(try echo([.f64(Double(-0.0).bitPattern)]) == [.f64(Double(-0.0).bitPattern)])
        }

        @Test
        func f32RoundTripsThroughNumber() throws {
            let instance = try instantiateJSC(
                """
                (module
                    (func (export "echo") (param f32) (result f32) (local.get 0))
                )
                """)
            let echo = try #require(instance.exports[function: "echo"])
            #expect(try echo([.f32(Float(0.5).bitPattern)]) == [.f32(Float(0.5).bitPattern)])
            #expect(try echo([.f32(Float(-0.0).bitPattern)]) == [.f32(Float(-0.0).bitPattern)])
        }

        @Test
        func startFunctionRunsExactlyOnce() throws {
            let instance = try instantiateJSC(
                """
                (module
                    (global $counter (mut i32) (i32.const 0))
                    (func $init (global.set $counter (i32.add (global.get $counter) (i32.const 1))))
                    (start $init)
                    (func (export "count") (result i32) (global.get $counter))
                )
                """)
            let count = try #require(instance.exports[function: "count"])
            #expect(try count() == [.i32(1)])
        }

        @Test
        func unrepresentableResultTypeThrows() throws {
            let instance = try instantiateJSC(
                """
                (module
                    (func (export "nothing") (result externref) (ref.null extern))
                )
                """)
            let nothing = try #require(instance.exports[function: "nothing"])
            #expect(throws: (any Error).self) { try nothing() }
        }

        @Test
        func moduleParsedFromOffsetSliceRuns() throws {
            let binary = try wat2wasm("(module (func (export \"answer\") (result i32) (i32.const 42)))")
            let padded: [UInt8] = [0xFF] + binary + [0xFF]
            let store = makeJavaScriptCoreStore()
            let module = try parseWasm(bytes: padded[1..<(padded.count - 1)], engine: store.engine)
            let instance = try module.instantiate(store: store)
            let answer = try #require(instance.exports[function: "answer"])
            #expect(try answer() == [.i32(42)])
        }

        @Test
        func moduleParsedFromFileRuns() throws {
            let binary = try wat2wasm("(module (func (export \"answer\") (result i32) (i32.const 42)))")
            try withTemporaryFile(pathExtension: "wasm", containing: binary) { path in
                let store = makeJavaScriptCoreStore()
                let module = try parseWasm(filePath: path, engine: store.engine)
                let instance = try module.instantiate(store: store)
                let answer = try #require(instance.exports[function: "answer"])
                #expect(try answer() == [.i32(42)])
            }
        }

        enum UnsupportedEngineOption: CaseIterable {
            case fuelMetering
            case epochInterruption
            case interceptor

            var engine: Engine {
                let backend = EngineConfiguration.ExecutionBackend.javaScriptCore
                switch self {
                case .fuelMetering:
                    return Engine(configuration: EngineConfiguration(fuelMetering: true, executionBackend: backend))
                case .epochInterruption:
                    return Engine(configuration: EngineConfiguration(epochInterruption: true, executionBackend: backend))
                case .interceptor:
                    return Engine(
                        configuration: EngineConfiguration(executionBackend: backend),
                        interceptor: MultiplexingInterceptor([]))
                }
            }

            var message: String {
                switch self {
                case .fuelMetering: "fuel metering requires the interpreter execution backend"
                case .epochInterruption: "epoch interruption requires the interpreter execution backend"
                case .interceptor: "an engine interceptor requires the interpreter execution backend"
                }
            }
        }

        @Test(arguments: UnsupportedEngineOption.allCases)
        func unsupportedEngineOptionIsRefused(option: UnsupportedEngineOption) throws {
            let error = try #require(throws: WasmKitError.self) {
                try instantiateWat("(module)", in: Store(engine: option.engine))
            }
            #expect(error.description == option.message)
        }

        #if WasmDebuggingSupport
            @Test
            func debuggableInstantiationIsRefused() throws {
                let store = makeJavaScriptCoreStore()
                let module = try parseWasm(bytes: wat2wasm("(module (func (export \"_start\")))"), engine: store.engine)
                let error = try #require(throws: WasmKitError.self) {
                    try module.instantiate(store: store, isDebuggable: true)
                }
                #expect(error.description == "debugging requires the interpreter execution backend")
            }
        #endif

        #if ComponentModel
            @Test
            func componentCoreModuleRunsOnJavaScriptCore() throws {
                let store = makeJavaScriptCoreStore()
                let component = try parseComponent(
                    bytes: wat2wasm(
                        """
                        (component
                          (core module $m
                            (func (export "double") (param i32) (result i32)
                              (i32.add (local.get 0) (local.get 0))))
                          (core instance $i (instantiate $m))
                          (func (export "double") (param "value" s32) (result s32)
                            (canon lift (core func $i "double"))))
                        """),
                    engine: store.engine)
                let instance = try ComponentLoader(store: store).instantiate(component: component)
                guard case .function(let double) = instance.export("double") else {
                    Issue.record("the component exports no function named double")
                    return
                }
                let results = try double.invoke([.s32(21)])
                guard case .s32(let value)? = results.first else {
                    Issue.record("double returned \(results)")
                    return
                }
                #expect(value == 42)
            }
        #endif
    }

#endif
