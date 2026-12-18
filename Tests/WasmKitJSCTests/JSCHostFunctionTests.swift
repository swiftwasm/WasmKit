#if canImport(JavaScriptCore)

    import Testing
    import WasmKitJSC

    @Suite
    struct JSCHostFunctionTests {

        private static var addModule: [UInt8] {
            get throws {
                try TestSupport.wasm(
                    #"""
                    (module
                      (import "host" "add" (func (param i32 i32) (result i32)))
                      (func (export "run") (result i32) (call 0 (i32.const 1) (i32.const 2))))
                    """#)
            }
        }

        private static var pairModule: [UInt8] {
            get throws { try TestSupport.wasm(#"(module (import "host" "pair" (func (result i32 i64))) (func (export "run") (result i32 i64) (call 0)))"#) }
        }

        private static var catchModule: [UInt8] {
            get throws {
                try TestSupport.wasm(
                    #"""
                    (module
                      (import "host" "fail" (func $fail))
                      (import "host" "reenter" (func $reenter))
                      (func (export "swallow") (block $h (try_table (catch_all $h) (call $fail))))
                      (func (export "swallowThenTrap") (block $h (try_table (catch_all $h) (call $fail))) (unreachable))
                      (func (export "swallowThenReenter") (block $h (try_table (catch_all $h) (call $fail))) (call $reenter))
                      (func (export "inner")))
                    """#)
            }
        }

        private static var startCatchModule: [UInt8] {
            get throws {
                try TestSupport.wasm(
                    #"""
                    (module
                      (import "host" "fail" (func $fail))
                      (func $start (block $h (try_table (catch_all $h) (call $fail))))
                      (start $start))
                    """#)
            }
        }

        private static var hostEchoModule: [UInt8] {
            get throws {
                try TestSupport.wasm(
                    #"""
                    (module
                      (import "host" "echo" (func $echo (param i32 i64 f32 f64) (result i32 i64 f32 f64)))
                      (func (export "run") (param i32 i64 f32 f64) (result i32 i64 f32 f64)
                        (call $echo (local.get 0) (local.get 1) (local.get 2) (local.get 3))))
                    """#)
            }
        }

        private static var tickModule: [UInt8] {
            get throws { try TestSupport.wasm(#"(module (import "host" "tick" (func $tick)) (func (export "run") (call $tick) (call $tick)))"#) }
        }

        private static var escapedImportModule: [UInt8] {
            get throws {
                try TestSupport.wasm(
                    #"(module (import "\c3\85" "\e2\84\ab" (func (result i32))) (func (export "run") (result i32) (call 0)))"#)
            }
        }

        private static var nestedModule: [UInt8] {
            get throws {
                try TestSupport.wasm(
                    #"""
                    (module
                      (import "host" "fail" (func $fail))
                      (import "host" "reenter" (func $reenter))
                      (func (export "outer") (call $reenter))
                      (func (export "inner") (call $fail)))
                    """#)
            }
        }

        private struct Refusal: Error {}

        private static let voidType = FunctionType(parameters: [], results: [])

        private static let addType = FunctionType(parameters: [.i32, .i32], results: [.i32])

        private func imports(_ body: @escaping (JSCCaller, [Value]) throws -> [Value]) -> JSCImports {
            var imports = JSCImports()
            imports.define(module: "host", name: "add", type: Self.addType, body: body)
            return imports
        }

        private func run(_ bytes: [UInt8], _ arguments: [Value] = [], imports: JSCImports) throws -> [Value] {
            try JSCEngine().compile(bytes: bytes).instantiate(imports: imports).invoke("run", arguments)
        }

        @Test
        func closureSatisfiesImport() throws {
            #expect(try run(Self.addModule, imports: imports { [.i32($1[0].i32 &+ $1[1].i32)] }) == [.i32(3)])
        }

        @Test
        func multipleResults() throws {
            var imports = JSCImports()
            imports.define(module: "host", name: "pair", type: FunctionType(parameters: [], results: [.i32, .i64])) {
                _, _ in [.i32(7), .i64(0x8000_0000_0000_0001)]
            }
            #expect(try run(Self.pairModule, imports: imports) == [.i32(7), .i64(0x8000_0000_0000_0001)])
        }

        @Test(arguments: TestSupport.boundaryValues)
        func hostValuesRoundTrip(_ values: [Value]) throws {
            var received: [Value] = []
            var imports = JSCImports()
            let type = FunctionType(parameters: [.i32, .i64, .f32, .f64], results: [.i32, .i64, .f32, .f64])
            imports.define(module: "host", name: "echo", type: type) { _, arguments in
                received = arguments
                return arguments
            }
            #expect(try run(Self.hostEchoModule, values, imports: imports) == values)
            #expect(received == values)
        }

        @Test
        func voidHostFunction() throws {
            var calls = 0
            var imports = JSCImports()
            imports.define(module: "host", name: "tick", type: Self.voidType) { _, _ in
                calls += 1
                return []
            }
            #expect(try run(Self.tickModule, imports: imports) == [])
            #expect(calls == 2)
        }

        @Test
        func closureErrorRethrown() {
            #expect(throws: Refusal.self) { try run(Self.addModule, imports: imports { _, _ in throw Refusal() }) }
        }

        @Test
        func wrongResultCount() {
            let error = #expect(throws: JSCError.self) { try run(Self.addModule, imports: imports { _, _ in [] }) }
            #expect(error?.message.contains("returned 0 results, not 1") == true)
        }

        @Test
        func wrongResultType() {
            let error = #expect(throws: JSCError.self) {
                try run(Self.addModule, imports: imports { _, _ in [.f64(Double(1.5).bitPattern)] })
            }
            #expect(error?.message.contains("where i32 was declared") == true)
        }

        @Test
        func importNameEscapedInMessage() {
            var imports = JSCImports()
            imports.define(module: "\u{C5}", name: "\u{212B}", type: FunctionType(parameters: [], results: [.i32])) {
                _, _ in []
            }
            let error = #expect(throws: JSCError.self) { try run(Self.escapedImportModule, imports: imports) }
            #expect(error?.message == #"'\u{00C5}.\u{212B}' returned 0 results, not 1"#)
        }

        @Test
        func swallowedErrorRethrown() throws {
            let instance = try catchInstance()
            #expect(throws: Refusal.self) { try instance.invoke("swallow") }
        }

        @Test
        func swallowedErrorBeforeTrap() throws {
            let instance = try catchInstance()
            #expect(throws: Refusal.self) { try instance.invoke("swallowThenTrap") }
        }

        @Test
        func nestedCallOwnRecord() throws {
            var nestedResult: Result<[Value], any Error>?
            let instance = try catchInstance { instance in nestedResult = Result { try instance.invoke("inner") } }
            #expect(throws: Refusal.self) { try instance.invoke("swallowThenReenter") }
            #expect(try nestedResult?.get() == [])
        }

        @Test
        func firstHostErrorKept() throws {
            struct Later: Error {}
            let instance = try catchInstance { _ in throw Later() }
            #expect(throws: Refusal.self) { try instance.invoke("swallowThenReenter") }
        }

        @Test
        func caughtNestedError() throws {
            var caught: (any Error)?
            var imports = JSCImports()
            imports.define(module: "host", name: "fail", type: Self.voidType) { _, _ in throw Refusal() }
            imports.define(module: "host", name: "reenter", type: Self.voidType) { caller, _ in
                do { try caller.instance?.invoke("inner") } catch { caught = error }
                return []
            }
            let instance = try JSCEngine().compile(bytes: Self.nestedModule).instantiate(imports: imports)
            #expect(try instance.invoke("outer") == [])
            #expect(caught is Refusal)
        }

        @Test
        func redefinitionReplaces() throws {
            var imports = JSCImports()
            imports.define(module: "host", name: "add", type: Self.addType) { _, _ in [.i32(1)] }
            imports.define(module: "host", name: "add", type: Self.addType) { _, _ in [.i32(2)] }
            #expect(try run(Self.addModule, imports: imports) == [.i32(2)])
        }

        @Test
        func startSwallowedError() throws {
            var imports = JSCImports()
            imports.define(module: "host", name: "fail", type: Self.voidType) { _, _ in throw Refusal() }
            let module = try JSCEngine().compile(bytes: Self.startCatchModule)
            #expect(throws: Refusal.self) { try module.instantiate(imports: imports) }
        }

        private func catchInstance(reenter body: @escaping (JSCInstance) throws -> Void = { _ in }) throws -> JSCInstance {
            var imports = JSCImports()
            imports.define(module: "host", name: "fail", type: Self.voidType) { _, _ in throw Refusal() }
            imports.define(module: "host", name: "reenter", type: Self.voidType) { caller, _ in
                try body(try #require(caller.instance))
                return []
            }
            return try JSCEngine().compile(bytes: Self.catchModule).instantiate(imports: imports)
        }
    }

#endif
