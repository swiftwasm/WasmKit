import Testing
import WAT
import WasmParser

@testable import WasmKit

@Suite
struct FunctionReferenceTests {
    /// A module with an exported table, a `call_indirect` through it, and a
    /// function that stores a `funcref` argument into it.
    static let tableModule = """
        (module
          (type $ret (func (result i32)))
          (table (export "table") 2 funcref)
          (func (export "call") (param i32) (result i32)
            local.get 0
            call_indirect (type $ret))
          (func (export "store") (param i32 funcref)
            local.get 0
            local.get 1
            table.set))
        """

    static func instantiate(_ store: Store) throws -> Instance {
        try parseWasm(bytes: wat2wasm(tableModule)).instantiate(store: store)
    }

    @Test
    func wasmFunctionReferenceInstalledInTableIsCalled() throws {
        let store = Store(engine: Engine())
        let instance = try Self.instantiate(store)
        let other = try parseWasm(
            bytes: wat2wasm(#"(module (func (export "f") (result i32) i32.const 42))"#)
        ).instantiate(store: store)
        let f = try #require(other.exports[function: "f"])
        let table = try #require(instance.exports[table: "table"])

        table[1] = f.reference

        #expect(table[1] == f.reference)
        #expect(try instance.exports[function: "call"]!([.i32(1)]) == [.i32(42)])
    }

    @Test
    func hostFunctionReferenceInstalledInTableIsCalled() throws {
        let store = Store(engine: Engine())
        let instance = try Self.instantiate(store)
        let host = Function(store: store, parameters: [], results: [.i32]) { _, _ in [.i32(7)] }
        let table = try #require(instance.exports[table: "table"])

        table[0] = host.reference

        #expect(try instance.exports[function: "call"]!([.i32(0)]) == [.i32(7)])
    }

    @Test
    func functionReferencePassedAsFuncrefValueIsCalled() throws {
        let store = Store(engine: Engine())
        let instance = try Self.instantiate(store)
        let host = Function(store: store, parameters: [], results: [.i32]) { _, _ in [.i32(9)] }

        try instance.exports[function: "store"]!([.i32(1), .ref(host.reference)])

        #expect(try instance.exports[function: "call"]!([.i32(1)]) == [.i32(9)])
    }

    @Test
    func referenceIsStablePerFunction() throws {
        let store = Store(engine: Engine())
        let a = Function(store: store, parameters: []) { _, _ in [] }
        let b = Function(store: store, parameters: []) { _, _ in [] }

        #expect(a.reference == a.reference)
        #expect(a.reference != b.reference)
        #expect(a.reference != .function(nil))
    }
}
