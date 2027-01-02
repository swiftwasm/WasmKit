#if canImport(JavaScriptCore)

    import Testing
    import WasmKitJSC

    @Suite
    struct JSCMemoryTests {

        private static var memoryModule: [UInt8] {
            get throws {
                try TestSupport.wasm(
                    #"""
                    (module
                      (memory (export "memory") 1)
                      (func (export "load") (param i32) (result i32) (i32.load8_u (local.get 0)))
                      (func (export "store") (param i32 i32) (i32.store8 (local.get 0) (local.get 1)))
                      (func (export "grow") (param i32) (result i32) (memory.grow (local.get 0))))
                    """#)
            }
        }

        private static var importingModule: [UInt8] {
            get throws {
                try TestSupport.wasm(
                    #"""
                    (module
                      (import "env" "memory" (memory 1))
                      (func (export "load") (param i32) (result i32) (i32.load8_u (local.get 0))))
                    """#)
            }
        }

        @Test
        func hostWriteGuestRead() throws {
            let instance = try JSCEngine().compile(bytes: Self.memoryModule).instantiate()
            let memory = try #require(try instance.memory(named: "memory"))
            try memory.withUnsafeMutableBufferPointer(offset: 8, count: 1) { $0[0] = 42 }
            #expect(try instance.invoke("load", [.i32(8)]) == [.i32(42)])
        }

        @Test
        func guestWriteHostRead() throws {
            let instance = try JSCEngine().compile(bytes: Self.memoryModule).instantiate()
            try instance.invoke("store", [.i32(9), .i32(7)])
            let memory = try #require(try instance.memory(named: "memory"))
            #expect(try memory.withUnsafeMutableBufferPointer(offset: 9, count: 1) { $0[0] } == 7)
        }

        @Test
        func outOfBoundsRange() throws {
            let instance = try JSCEngine().compile(bytes: Self.memoryModule).instantiate()
            let memory = try #require(try instance.memory(named: "memory"))
            let guest = TestSupport.expectTrap(.outOfBoundsMemoryAccess) {
                try instance.invoke("load", [.i32(65536)])
            }
            let host = TestSupport.expectTrap(.outOfBoundsMemoryAccess) {
                try memory.withUnsafeMutableBufferPointer(offset: 65535, count: 2) { _ in }
            }
            #expect(host?.text == guest?.text)
        }

        @Test(arguments: [0, 1, 65536] as [UInt])
        func hugeRangeRefused(_ offset: UInt) throws {
            let instance = try JSCEngine().compile(bytes: Self.memoryModule).instantiate()
            let memory = try #require(try instance.memory(named: "memory"))
            TestSupport.expectTrap(.outOfBoundsMemoryAccess) {
                try memory.withUnsafeMutableBufferPointer(offset: offset, count: .max) { _ in }
            }
        }

        @Test(arguments: [65536, 65537, UInt.max])
        func offsetPastEnd(_ offset: UInt) throws {
            let instance = try JSCEngine().compile(bytes: Self.memoryModule).instantiate()
            let memory = try #require(try instance.memory(named: "memory"))
            TestSupport.expectTrap(.outOfBoundsMemoryAccess) {
                try memory.withUnsafeMutableBufferPointer(offset: offset, count: 1) { _ in }
            }
        }

        @Test
        func zeroPageMemory() throws {
            let module = try TestSupport.wasm(#"(module (memory (export "memory") 0))"#)
            let memory = try #require(try JSCEngine().compile(bytes: module).instantiate().memory(named: "memory"))
            #expect(try memory.byteCount == 0)
            TestSupport.expectTrap(.outOfBoundsMemoryAccess) {
                try memory.withUnsafeMutableBufferPointer(offset: 0, count: 1) { _ in }
            }
        }

        @Test
        func negativeCount() throws {
            let instance = try JSCEngine().compile(bytes: Self.memoryModule).instantiate()
            let memory = try #require(try instance.memory(named: "memory"))
            let error = #expect(throws: JSCError.self) {
                try memory.withUnsafeMutableBufferPointer(offset: 0, count: -1) { _ in }
            }
            #expect(error?.message == "cannot access a negative byte count, -1")
        }

        @Test
        func emptyRangeAnyOffset() throws {
            let instance = try JSCEngine().compile(bytes: Self.memoryModule).instantiate()
            let memory = try #require(try instance.memory(named: "memory"))
            #expect(try memory.withUnsafeMutableBufferPointer(offset: .max, count: 0) { $0.baseAddress == nil && $0.isEmpty })
        }

        @Test
        func writesKeptOnThrow() throws {
            struct Refusal: Error {}
            let instance = try JSCEngine().compile(bytes: Self.memoryModule).instantiate()
            let memory = try #require(try instance.memory(named: "memory"))
            #expect(throws: Refusal.self) {
                try memory.withUnsafeMutableBufferPointer(offset: 4, count: 1) { buffer in
                    buffer[0] = 9
                    throw Refusal()
                }
            }
            #expect(try instance.invoke("load", [.i32(4)]) == [.i32(9)])
        }

        @Test
        func nestedAccess() throws {
            let instance = try JSCEngine().compile(bytes: Self.memoryModule).instantiate()
            let memory = try #require(try instance.memory(named: "memory"))
            try memory.withUnsafeMutableBufferPointer(offset: 0, count: 2) { outer in
                outer[0] = 9
                let inner = try memory.withUnsafeMutableBufferPointer(offset: 0, count: 2) { inner in
                    let before = inner[0]
                    inner[1] = 5
                    return before
                }
                #expect(inner == 0)
            }
            #expect(try instance.invoke("load", [.i32(0)]) == [.i32(9)])
            #expect(try instance.invoke("load", [.i32(1)]) == [.i32(0)])
        }

        @Test
        func growthVisible() throws {
            let instance = try JSCEngine().compile(bytes: Self.memoryModule).instantiate()
            let memory = try #require(try instance.memory(named: "memory"))
            #expect(try instance.invoke("grow", [.i32(1)]) == [.i32(1)])
            #expect(try memory.byteCount == 131072)
            try memory.withUnsafeMutableBufferPointer(offset: 131071, count: 1) { $0[0] = 5 }
            #expect(try instance.invoke("load", [.i32(131071)]) == [.i32(5)])
        }

        @Test
        func growAfterHostAccess() throws {
            let instance = try JSCEngine().compile(bytes: Self.memoryModule).instantiate()
            let memory = try #require(try instance.memory(named: "memory"))
            try memory.withUnsafeMutableBufferPointer(offset: 0, count: 1) { $0[0] = 1 }
            #expect(try instance.invoke("grow", [.i32(1)]) == [.i32(1)])
            try memory.withUnsafeMutableBufferPointer(offset: 65536, count: 1) { $0[0] = 2 }
            #expect(try instance.invoke("load", [.i32(0)]) == [.i32(1)])
            #expect(try instance.invoke("load", [.i32(65536)]) == [.i32(2)])
        }

        @Test
        func growInsideBody() throws {
            let instance = try JSCEngine().compile(bytes: Self.memoryModule).instantiate()
            let memory = try #require(try instance.memory(named: "memory"))
            var grown: [Value] = []
            try memory.withUnsafeMutableBufferPointer(offset: 0, count: 1) { buffer in
                buffer[0] = 3
                grown = try instance.invoke("grow", [.i32(1)])
            }
            #expect(grown == [.i32(1)])
            #expect(try instance.invoke("load", [.i32(0)]) == [.i32(3)])
            #expect(try memory.byteCount == 131072)
        }

        @Test
        func viewBuiltOncePerBuffer() throws {
            let engine = try JSCEngine()
            let instance = try engine.compile(bytes: Self.memoryModule).instantiate()
            #expect(
                TestSupport.exception(
                    raisedBy: """
                        globalThis.views = 0;
                        Uint8Array = new Proxy(Uint8Array, {
                          construct(target, args) { views++; return new target(...args); }
                        });
                        """, in: engine) == nil)
            let memory = try #require(try instance.memory(named: "memory"))
            for _ in 0..<5 { try memory.withUnsafeMutableBufferPointer(offset: 0, count: 1) { _ in } }
            #expect(TestSupport.number(of: "views", in: engine) == 1)
            #expect(try instance.invoke("grow", [.i32(1)]) == [.i32(1)])
            try memory.withUnsafeMutableBufferPointer(offset: 65536, count: 1) { $0[0] = 1 }
            #expect(TestSupport.number(of: "views", in: engine) == 2)
        }

        @Test
        func importedMemoryShared() throws {
            let engine = try JSCEngine()
            let exporting = try engine.compile(bytes: Self.memoryModule).instantiate()
            var imports = JSCImports()
            imports.define(module: "env", name: "memory", memory: try #require(try exporting.memory(named: "memory")))
            let importing = try engine.compile(bytes: Self.importingModule).instantiate(imports: imports)
            try exporting.invoke("store", [.i32(3), .i32(99)])
            #expect(try importing.invoke("load", [.i32(3)]) == [.i32(99)])
        }
    }

#endif
