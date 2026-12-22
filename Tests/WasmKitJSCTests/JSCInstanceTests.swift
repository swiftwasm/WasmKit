#if canImport(JavaScriptCore)

    import Testing
    import WasmKitJSC

    @Suite
    struct JSCInstanceTests {

        private static var addModule: [UInt8] {
            get throws {
                try TestSupport.wasm(
                    #"""
                    (module
                      (memory (export "memory") 1)
                      (func (export "add") (param i32 i32) (result i32) (i32.add (local.get 0) (local.get 1))))
                    """#)
            }
        }

        private static var echoModule: [UInt8] {
            get throws {
                try TestSupport.wasm(
                    #"""
                    (module
                      (func (export "echo") (param i32 i64 f32 f64) (result f64 f32 i64 i32)
                        (local.get 3) (local.get 2) (local.get 1) (local.get 0)))
                    """#)
            }
        }

        private static var referenceExportModule: [UInt8] {
            get throws {
                try TestSupport.wasm(
                    #"""
                    (module
                      (memory (export "memory") 1)
                      (func (export "returnsRef") (result externref) (i32.store8 (i32.const 0) (i32.const 1)) (ref.null extern)))
                    """#)
            }
        }

        private static var parameterExportModule: [UInt8] {
            get throws { try TestSupport.wasm(#"(module (func (export "takesRef") (param externref)))"#) }
        }

        private static var refusedSpellingModule: [UInt8] {
            get throws { try TestSupport.wasm(#"(module (func (export "\e2\84\ab") (param externref)))"#) }
        }

        private static var emptyNameModule: [UInt8] {
            get throws { try TestSupport.wasm(#"(module (func (export "") (result i32) (i32.const 3)))"#) }
        }

        private static var nulNameModule: [UInt8] {
            get throws {
                try TestSupport.wasm(
                    #"""
                    (module
                      (func (export "a") (result i32) (i32.const 1))
                      (func (export "a\00b") (result i32) (i32.const 2)))
                    """#)
            }
        }

        private static var equivalentNamesModule: [UInt8] {
            get throws {
                try TestSupport.wasm(
                    #"""
                    (module
                      (memory (export "\c3\a9") 1)
                      (func (export "e\cc\81") (result i32) (i32.const 7))
                      (func (export "\c3\85") (result i32) (i32.const 1))
                      (func (export "\e2\84\ab") (result f64) (f64.const 2.5))
                      (func (export "A\cc\8a") (result i32) (i32.const 3)))
                    """#)
            }
        }

        private func makeInstance() throws -> JSCInstance {
            try JSCEngine().compile(bytes: Self.addModule).instantiate()
        }

        @Test
        func typedCall() throws {
            let instance = try makeInstance()
            #expect(try instance.invoke("add", [.i32(1), .i32(2)]) == [.i32(3)])
            #expect(
                instance.exportedFunctionType(named: "add")
                    == FunctionType(parameters: [.i32, .i32], results: [.i32]))
            #expect(instance.exportedFunctionType(named: "memory") == nil)
        }

        @Test(arguments: TestSupport.boundaryValues)
        func valuesRoundTrip(_ values: [Value]) throws {
            let instance = try JSCEngine().compile(bytes: Self.echoModule).instantiate()
            #expect(try instance.invoke("echo", values) == values.reversed())
        }

        @Test
        func nanCanonicalized() throws {
            let instance = try JSCEngine().compile(bytes: Self.echoModule).instantiate()
            let results = try instance.invoke("echo", [.i32(0), .i64(0), .f32(0xFFC0_0001), .f64(0xFFF8_0000_0000_0001)])
            #expect(results == [.f64(0x7FF8_0000_0000_0000), .f32(0x7FC0_0000), .i64(0), .i32(0)])
        }

        @Test
        func referenceExportRefused() throws {
            let instance = try JSCEngine().compile(bytes: Self.referenceExportModule).instantiate()
            let error = #expect(throws: JSCError.self) { try instance.invoke("returnsRef") }
            #expect(error?.message == "'returnsRef' has the type () -> (externref), which cannot cross the JS boundary")
            let memory = try #require(try instance.memory(named: "memory"))
            #expect(try memory.withUnsafeMutableBufferPointer(offset: 0, count: 1) { $0[0] } == 0)
        }

        @Test
        func parameterExportRefused() throws {
            let instance = try JSCEngine().compile(bytes: Self.parameterExportModule).instantiate()
            let error = #expect(throws: JSCError.self) { try instance.invoke("takesRef") }
            #expect(error?.message == "'takesRef' has the type (externref) -> (), which cannot cross the JS boundary")
        }

        @Test
        func repeatedCalls() throws {
            let module = try TestSupport.wasm(
                #"""
                (module
                  (func (export "one") (result i32) (i32.const 1))
                  (func (export "two") (result i32) (i32.const 2)))
                """#)
            let instance = try JSCEngine().compile(bytes: module).instantiate()
            for _ in 0..<2 {
                #expect(try instance.invoke("one") == [.i32(1)])
                #expect(try instance.invoke("two") == [.i32(2)])
            }
        }

        @Test
        func emptyExportName() throws {
            let instance = try JSCEngine().compile(bytes: Self.emptyNameModule).instantiate()
            #expect(try instance.invoke("") == [.i32(3)])
        }

        @Test
        func nulInExportName() throws {
            let instance = try JSCEngine().compile(bytes: Self.nulNameModule).instantiate()
            #expect(try instance.invoke("a\u{0}b") == [.i32(2)])
            #expect(try instance.invoke("a") == [.i32(1)])
        }

        @Test
        func equivalentExportNames() throws {
            let instance = try JSCEngine().compile(bytes: Self.equivalentNamesModule).instantiate()
            #expect(try instance.invoke("\u{C5}") == [.i32(1)])
            #expect(try instance.invoke("\u{212B}") == [.f64(Double(2.5).bitPattern)])
            #expect(try instance.invoke("A\u{30A}") == [.i32(3)])
            #expect(instance.exportedFunctionType(named: "\u{212B}") == FunctionType(parameters: [], results: [.f64]))
        }

        @Test
        func equivalentExportKinds() throws {
            let instance = try JSCEngine().compile(bytes: Self.equivalentNamesModule).instantiate()
            #expect(try instance.memory(named: "\u{E9}") != nil)
            #expect(try instance.memory(named: "e\u{301}") == nil)
            #expect(instance.exportedFunctionType(named: "\u{E9}") == nil)
            #expect(try instance.invoke("e\u{301}") == [.i32(7)])
        }

        @Test
        func escapedExportMessages() throws {
            let instance = try JSCEngine().compile(bytes: Self.equivalentNamesModule).instantiate()
            let missing = #expect(throws: JSCError.self) { try instance.invoke("\u{E9}") }
            #expect(missing?.message == #"no function is exported as '\u{00E9}'"#)
            let mismatch = #expect(throws: JSCError.self) { try instance.invoke("\u{212B}", [.i32(1)]) }
            #expect(mismatch?.message == #"'\u{212B}' takes [], not [i32(1)]"#)
            let refusing = try JSCEngine().compile(bytes: Self.refusedSpellingModule).instantiate()
            let refused = #expect(throws: JSCError.self) { try refusing.invoke("\u{212B}") }
            #expect(refused?.message == #"'\u{212B}' has the type (externref) -> (), which cannot cross the JS boundary"#)
        }

        @Test
        func instantiatesTwice() throws {
            let module = try JSCEngine().compile(bytes: Self.addModule)
            let first = try module.instantiate()
            let second = try module.instantiate()
            try #require(try first.memory(named: "memory")).withUnsafeMutableBufferPointer(offset: 0, count: 1) { $0[0] = 1 }
            #expect(try #require(try second.memory(named: "memory")).withUnsafeMutableBufferPointer(offset: 0, count: 1) { $0[0] } == 0)
            #expect(try second.invoke("add", [.i32(1), .i32(2)]) == [.i32(3)])
        }

        @Test
        func wrongArgumentCount() throws {
            let instance = try makeInstance()
            let error = #expect(throws: JSCError.self) { try instance.invoke("add", [.i32(1)]) }
            #expect(error?.message == "'add' takes [i32, i32], not [i32(1)]")
        }

        /// JS would convert a 1.5 argument to the `i32` 1.
        @Test
        func wrongArgumentType() throws {
            let instance = try makeInstance()
            let error = #expect(throws: JSCError.self) {
                try instance.invoke("add", [.i32(1), .f64(Double(1.5).bitPattern)])
            }
            #expect(error?.message.hasPrefix("'add' takes [i32, i32], not") == true)
        }

        @Test
        func unknownExport() throws {
            let instance = try makeInstance()
            let error = #expect(throws: JSCError.self) { try instance.invoke("memory") }
            #expect(error?.message == "no function is exported as 'memory'")
        }

        @Test
        func memoryCached() throws {
            let instance = try makeInstance()
            let first = try #require(try instance.memory(named: "memory"))
            let second = try #require(try instance.memory(named: "memory"))
            #expect(first === second)
        }

        @Test
        func memoryNameMismatch() throws {
            let instance = try makeInstance()
            #expect(try instance.memory(named: "add") == nil)
        }
    }

#endif
