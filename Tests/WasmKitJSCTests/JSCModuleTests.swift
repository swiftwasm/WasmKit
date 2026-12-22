#if canImport(JavaScriptCore)

    import Testing
    import WasmKitJSC

    @Suite
    struct JSCModuleTests {

        private static var functionImportModule: [UInt8] {
            get throws { try TestSupport.wasm(#"(module (import "host" "add" (func (param i32 i32) (result i32))))"#) }
        }

        private static var memoryImportModule: [UInt8] {
            get throws { try TestSupport.wasm(#"(module (import "env" "memory" (memory 1)))"#) }
        }

        private static var memoryExportModule: [UInt8] {
            get throws { try TestSupport.wasm(#"(module (memory (export "memory") 1))"#) }
        }

        private static var nulImportModule: [UInt8] {
            get throws {
                try TestSupport.wasm(
                    #"""
                    (module
                      (import "host" "f" (func $f (result i32)))
                      (import "host" "f\00g" (func $fg (result i32)))
                      (func (export "run") (result i32) (i32.add (i32.mul (call $f) (i32.const 10)) (call $fg))))
                    """#)
            }
        }

        private static var protoNameModule: [UInt8] {
            get throws {
                try TestSupport.wasm(
                    #"""
                    (module
                      (import "__proto__" "f" (func $f (result i32)))
                      (import "env" "__proto__" (func $g (result i32)))
                      (func (export "run") (result i32) (i32.add (i32.mul (call $f) (i32.const 10)) (call $g))))
                    """#)
            }
        }

        private static var equivalentImportModule: [UInt8] {
            get throws {
                try TestSupport.wasm(
                    #"""
                    (module
                      (import "m" "\c3\85" (func $a (result i32)))
                      (import "m" "\e2\84\ab" (func $b (result i32)))
                      (import "\c3\85" "x" (func $c (result i32)))
                      (import "\e2\84\ab" "x" (func $d (result i32)))
                      (func (export "run") (result i32 i32 i32 i32) (call $a) (call $b) (call $c) (call $d)))
                    """#)
            }
        }

        private static var spellingImportModule: [UInt8] {
            get throws { try TestSupport.wasm(#"(module (import "\e2\84\ab" "\e2\84\ab" (func (result i32))))"#) }
        }

        private static var emptyImportModule: [UInt8] {
            get throws { try TestSupport.wasm(#"(module (import "" "" (func $f (result i32))) (func (export "run") (result i32) (call $f)))"#) }
        }

        private static var referenceImportModule: [UInt8] {
            get throws { try TestSupport.wasm(#"(module (import "host" "convert" (func (param v128) (result externref))))"#) }
        }

        private static var twoPageImportModule: [UInt8] {
            get throws { try TestSupport.wasm(#"(module (import "env" "memory" (memory 2)))"#) }
        }

        private static var parameterImportModule: [UInt8] {
            get throws { try TestSupport.wasm(#"(module (import "host" "take" (func (param v128))))"#) }
        }

        private static var startThrowModule: [UInt8] {
            get throws { try TestSupport.wasm(#"(module (tag $t) (func $start (throw $t)) (start $start))"#) }
        }

        private static var startTrapModule: [UInt8] {
            get throws { try TestSupport.wasm(#"(module (func $start (unreachable)) (start $start))"#) }
        }

        private static let addType = FunctionType(parameters: [.i32, .i32], results: [.i32])

        private func instantiate(_ bytes: [UInt8], imports: JSCImports = JSCImports()) throws {
            _ = try JSCEngine().compile(bytes: bytes).instantiate(imports: imports)
        }

        @Test
        func missingImport() {
            let error = #expect(throws: JSCError.self) { try instantiate(Self.functionImportModule) }
            #expect(error?.message == "the import 'host.add' has no definition")
        }

        @Test
        func mismatchedImportType() {
            var imports = JSCImports()
            imports.define(module: "host", name: "add", type: FunctionType(parameters: [.i32], results: [.i32])) {
                _, _ in [.i32(0)]
            }
            let error = #expect(throws: JSCError.self) { try instantiate(Self.functionImportModule, imports: imports) }
            #expect(
                error?.message
                    == "the import 'host.add' declares the type (i32, i32) -> (i32), and its definition has (i32) -> (i32)")
        }

        @Test(arguments: [
            (#"(module (import "env" "g" (global i32)))"#, "global"),
            (#"(module (import "env" "g" (table 1 funcref)))"#, "table"),
            (#"(module (import "env" "g" (tag)))"#, "tag"),
        ])
        func unsupportedImportKind(wat: String, kind: String) {
            let error = #expect(throws: JSCError.self) { try instantiate(TestSupport.wasm(wat)) }
            #expect(error?.message == "the import 'env.g' is a \(kind), which JSCImports cannot define")
        }

        @Test
        func referenceImportRefused() {
            var imports = JSCImports()
            imports.define(
                module: "host", name: "convert", type: FunctionType(parameters: [.v128], results: [.ref(.externRef)])
            ) { _, _ in [.ref(.extern(nil))] }
            let error = #expect(throws: JSCError.self) { try instantiate(Self.referenceImportModule, imports: imports) }
            #expect(
                error?.message == "the import 'host.convert' has the type (v128) -> (externref), which cannot cross the JS boundary")
        }

        @Test
        func kindMismatch() throws {
            var memoryForFunction = JSCImports()
            let exporter = try JSCEngine().compile(bytes: Self.memoryExportModule).instantiate()
            memoryForFunction.define(module: "host", name: "add", memory: try #require(try exporter.memory(named: "memory")))
            let functionError = #expect(throws: JSCError.self) {
                try instantiate(Self.functionImportModule, imports: memoryForFunction)
            }
            #expect(functionError?.message == "the import 'host.add' is a function, and its definition is a memory")

            var functionForMemory = JSCImports()
            functionForMemory.define(module: "env", name: "memory", type: Self.addType) { _, _ in [.i32(0)] }
            let memoryError = #expect(throws: JSCError.self) {
                try instantiate(Self.memoryImportModule, imports: functionForMemory)
            }
            #expect(memoryError?.message == "the import 'env.memory' is a memory, and its definition is a function")
        }

        @Test
        func importedMemoryTooSmall() throws {
            let engine = try JSCEngine()
            let exporter = try engine.compile(bytes: Self.memoryExportModule).instantiate()
            var imports = JSCImports()
            imports.define(module: "env", name: "memory", memory: try #require(try exporter.memory(named: "memory")))
            let error = #expect(throws: JSCError.self) {
                try engine.compile(bytes: Self.twoPageImportModule).instantiate(imports: imports)
            }
            #expect(error?.message.hasPrefix("LinkError: Memory import env:memory provided a 'size' that is smaller") == true)
        }

        @Test
        func parameterImportRefused() {
            var imports = JSCImports()
            imports.define(module: "host", name: "take", type: FunctionType(parameters: [.v128], results: [])) { _, _ in [] }
            let error = #expect(throws: JSCError.self) { try instantiate(Self.parameterImportModule, imports: imports) }
            #expect(error?.message == "the import 'host.take' has the type (v128) -> (), which cannot cross the JS boundary")
        }

        @Test
        func startTrap() {
            TestSupport.expectTrap(.unreachable) { try instantiate(Self.startTrapModule) }
        }

        @Test
        func startException() {
            #expect(throws: JSCGuestException.self) { try instantiate(Self.startThrowModule) }
        }

        @Test(arguments: [
            (#"(module (memory 1) (data (i32.const 65536) "x"))"#, JSCTrap.Kind.outOfBoundsMemoryAccess),
            (#"(module (memory 0) (data (i32.const 0) "a"))"#, .outOfBoundsMemoryAccess),
            (#"(module (table 1 funcref) (func $f) (elem (i32.const 1) $f))"#, .outOfBoundsTableAccess),
        ])
        func segmentOutOfBounds(wat: String, kind: JSCTrap.Kind) {
            TestSupport.expectTrap(kind) { try instantiate(TestSupport.wasm(wat)) }
        }

        @Test
        func foreignEngineMemory() throws {
            let other = try JSCEngine().compile(bytes: Self.memoryExportModule).instantiate()
            var imports = JSCImports()
            imports.define(module: "env", name: "memory", memory: try #require(try other.memory(named: "memory")))
            let error = #expect(throws: JSCError.self) { try instantiate(Self.memoryImportModule, imports: imports) }
            #expect(error?.message == "the memory defined for the import 'env.memory' belongs to another engine")
        }

        @Test
        func nulInImportName() throws {
            var imports = JSCImports()
            let type = FunctionType(parameters: [], results: [.i32])
            imports.define(module: "host", name: "f", type: type) { _, _ in [.i32(1)] }
            imports.define(module: "host", name: "f\u{0}g", type: type) { _, _ in [.i32(2)] }
            let instance = try JSCEngine().compile(bytes: Self.nulImportModule).instantiate(imports: imports)
            #expect(try instance.invoke("run") == [.i32(12)])
        }

        @Test
        func equivalentImportNames() throws {
            var imports = JSCImports()
            let type = FunctionType(parameters: [], results: [.i32])
            imports.define(module: "m", name: "\u{C5}", type: type) { _, _ in [.i32(1)] }
            imports.define(module: "m", name: "\u{212B}", type: type) { _, _ in [.i32(2)] }
            imports.define(module: "\u{C5}", name: "x", type: type) { _, _ in [.i32(3)] }
            imports.define(module: "\u{212B}", name: "x", type: type) { _, _ in [.i32(4)] }
            let instance = try JSCEngine().compile(bytes: Self.equivalentImportModule).instantiate(imports: imports)
            #expect(try instance.invoke("run") == [.i32(1), .i32(2), .i32(3), .i32(4)])
        }

        @Test
        func equivalentImportMessage() {
            var imports = JSCImports()
            imports.define(module: "\u{C5}", name: "\u{C5}", type: FunctionType(parameters: [], results: [.i32])) { _, _ in
                [.i32(1)]
            }
            let error = #expect(throws: JSCError.self) { try instantiate(Self.spellingImportModule, imports: imports) }
            #expect(error?.message == #"the import '\u{212B}.\u{212B}' has no definition"#)
        }

        @Test
        func emptyImportName() throws {
            var imports = JSCImports()
            imports.define(module: "", name: "", type: FunctionType(parameters: [], results: [.i32])) { _, _ in [.i32(4)] }
            let instance = try JSCEngine().compile(bytes: Self.emptyImportModule).instantiate(imports: imports)
            #expect(try instance.invoke("run") == [.i32(4)])
        }

        /// Passes with an ordinary prototype too, since the `__proto__` setter accepts these object
        /// values. `JSCEnginePropertiesTests.ownProtoProperty` needs the null prototype.
        @Test
        func protoImportNames() throws {
            var imports = JSCImports()
            let type = FunctionType(parameters: [], results: [.i32])
            imports.define(module: "__proto__", name: "f", type: type) { _, _ in [.i32(1)] }
            imports.define(module: "env", name: "__proto__", type: type) { _, _ in [.i32(2)] }
            let instance = try JSCEngine().compile(bytes: Self.protoNameModule).instantiate(imports: imports)
            #expect(try instance.invoke("run") == [.i32(12)])
        }
    }

#endif
