#if canImport(JavaScriptCore)

    import Testing
    import WasmKitJSC

    @Suite
    struct JSCCallerTests {

        private static var sumModule: [UInt8] {
            get throws {
                try TestSupport.wasm(
                    #"""
                    (module
                      (import "host" "sum" (func $sum (param i32 i32) (result i32)))
                      (memory (export "memory") 1)
                      (data (i32.const 16) "\01\02\03\04")
                      (func (export "run") (result i32) (call $sum (i32.const 16) (i32.const 4))))
                    """#)
            }
        }

        private static var startModule: [UInt8] {
            get throws { try TestSupport.wasm(#"(module (import "host" "touch" (func $touch)) (start $touch))"#) }
        }

        private static let sumType = FunctionType(parameters: [.i32, .i32], results: [.i32])

        private static var sumImports: JSCImports {
            var imports = JSCImports()
            imports.define(module: "host", name: "sum", type: sumType) { caller, arguments in
                let memory = try #require(try caller.instance?.memory(named: "memory"))
                let sum = try memory.withUnsafeMutableBufferPointer(
                    offset: UInt(arguments[0].i32), count: Int(arguments[1].i32)
                ) { $0.reduce(0) { $0 + UInt32($1) } }
                return [.i32(sum)]
            }
            return imports
        }

        @Test
        func callerReadsMemory() throws {
            let instance = try JSCEngine().compile(bytes: Self.sumModule).instantiate(imports: Self.sumImports)
            #expect(try instance.invoke("run") == [.i32(10)])
        }

        @Test
        func callersPerInstance() throws {
            let module = try JSCEngine().compile(bytes: Self.sumModule)
            let imports = Self.sumImports
            let first = try module.instantiate(imports: imports)
            let second = try module.instantiate(imports: imports)
            try #require(try first.memory(named: "memory")).withUnsafeMutableBufferPointer(offset: 16, count: 1) { $0[0] = 11 }
            #expect(try first.invoke("run") == [.i32(20)])
            #expect(try second.invoke("run") == [.i32(10)])
        }

        @Test
        func callerInstance() throws {
            weak var fromCaller: JSCInstance?
            var imports = JSCImports()
            imports.define(module: "host", name: "sum", type: Self.sumType) { caller, _ in
                fromCaller = caller.instance
                return [.i32(0)]
            }
            let instance = try JSCEngine().compile(bytes: Self.sumModule).instantiate(imports: imports)
            try instance.invoke("run")
            #expect(fromCaller === instance)
        }

        @Test
        func callerInstanceDuringStart() throws {
            var calls = 0
            var instanceWasNil = false
            var imports = JSCImports()
            imports.define(module: "host", name: "touch", type: FunctionType(parameters: [], results: [])) {
                caller, _ in
                calls += 1
                instanceWasNil = caller.instance == nil
                return []
            }
            _ = try JSCEngine().compile(bytes: Self.startModule).instantiate(imports: imports)
            #expect(calls == 1)
            #expect(instanceWasNil)
        }

        @Test
        func callerInstanceIsWeak() throws {
            var kept: JSCCaller?
            weak var weakInstance: JSCInstance?
            do {
                var imports = JSCImports()
                imports.define(module: "host", name: "sum", type: Self.sumType) { caller, _ in
                    kept = caller
                    return [.i32(0)]
                }
                let instance = try JSCEngine().compile(bytes: Self.sumModule).instantiate(imports: imports)
                weakInstance = instance
                try instance.invoke("run")
                #expect(kept?.instance === instance)
            }
            #expect(weakInstance == nil)
            #expect(kept?.instance == nil)
        }
    }

#endif
