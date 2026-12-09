import Testing
import WAT

@testable import WasmKit
@testable import WasmParser

@Suite
struct HostModuleTests {
    @Test
    func importMemory() throws {
        let engine = Engine()
        let store = Store(engine: engine)
        let memoryType = MemoryType(min: 1, max: nil)
        let memory = try WasmKit.Memory(store: store, type: memoryType)
        let imports: Imports = [
            "env": ["memory": memory]
        ]

        let module = try parseWasm(
            bytes: wat2wasm(
                """
                (module
                    (import "env" "memory" (memory 1))
                )
                """))
        #expect(throws: Never.self) { try module.instantiate(store: store, imports: imports) }
        // Ensure the allocated address is valid
        _ = try memory.withUnsafeBufferPointer(offset: 0, count: 4) {
            $0
        }
    }

    @Test
    func reentrancy() throws {
        let engine = Engine()
        let store = Store(engine: engine)
        let voidSignature = WasmTypes.FunctionType(parameters: [], results: [])
        let module = try parseWasm(
            bytes: wat2wasm(
                """
                (module
                    (import "env" "bar" (func $bar))
                    (import "env" "qux" (func $qux))
                    (func (export "foo")
                        (call $bar)
                        (call $bar)
                        (call $bar)
                    )
                    (func (export "baz")
                        (call $qux)
                    )
                )
                """)
        )

        var isExecutingFoo = false
        var isQuxCalled = false
        let imports: Imports = [
            "env": [
                "bar": Function(store: store, type: voidSignature) { caller, _ in
                    // Ensure "invoke" executes instructions under the current call
                    #expect(isExecutingFoo == false, "bar should not be called recursively")
                    isExecutingFoo = true
                    defer { isExecutingFoo = false }
                    let foo = try #require(caller.instance?.exportedFunction(name: "baz"))
                    _ = try foo()
                    return []
                },
                "qux": Function(store: store, type: voidSignature) { caller, _ in
                    #expect(isExecutingFoo == true)
                    isQuxCalled = true
                    return []
                },
            ]
        ]
        let instance = try module.instantiate(store: store, imports: imports)
        // Check foo(wasm) -> bar(host) -> baz(wasm) -> qux(host)
        let foo = try #require(instance.exports[function: "foo"])
        try foo()
        #expect(isQuxCalled == true)
    }

    @Test
    func growTableFromHost() throws {
        let store = Store(engine: Engine())
        let module = try parseWasm(
            bytes: wat2wasm(
                """
                (module
                    (table (export "table") 1 funcref)
                    (func (export "size") (result i32) (table.size 0))
                )
                """))
        let instance = try module.instantiate(store: store)
        let table = try #require(instance.exports[table: "table"])
        #expect(try table.grow(by: 2, value: .function(nil), store: store))
        #expect(table.count == 3)
        #expect(try instance.exports[function: "size"]?.invoke() == [.i32(3)])
    }

    @Test
    func callFunctionPlacedInTableFromHost() throws {
        let store = Store(engine: Engine())
        let module = try parseWasm(
            bytes: wat2wasm(
                """
                (module
                    (table (export "table") 1 funcref)
                    (type $ret (func (result i32)))
                    (func (export "forty_two") (result i32) (i32.const 42))
                    (func (export "call") (param i32) (result i32) (call_indirect (type $ret) (local.get 0)))
                )
                """))
        let instance = try module.instantiate(store: store)
        let table = try #require(instance.exports[table: "table"])
        let fortyTwo = try #require(instance.exports[function: "forty_two"])
        let call = try #require(instance.exports[function: "call"])
        table[0] = fortyTwo.reference
        #expect(try call([.i32(0)]) == [.i32(42)])
        #expect(try table.grow(by: 1, value: fortyTwo.reference, store: store))
        #expect(try call([.i32(1)]) == [.i32(42)])
    }

    @Test
    func refuseTableGrowthPastMaximum() throws {
        let store = Store(engine: Engine())
        let module = try parseWasm(bytes: wat2wasm(#"(module (table (export "table") 1 2 funcref))"#))
        let table = try #require(try module.instantiate(store: store).exports[table: "table"])
        #expect(try table.grow(by: 2, value: .function(nil), store: store) == false)
        #expect(table.count == 1)
    }
}
