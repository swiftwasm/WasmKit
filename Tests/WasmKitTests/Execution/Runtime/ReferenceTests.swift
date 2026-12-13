import Testing
import WAT
import WasmParser

@testable import WasmKit

@Suite
struct ReferenceTests {
    /// A module with an exported table, a `call_indirect` through it, a
    /// function that stores a `funcref` argument into it, and a `funcref`
    /// global.
    static let tableModule = """
        (module
          (type $ret (func (result i32)))
          (table (export "table") 2 funcref)
          (table (export "typed") 1 (ref null $ret))
          (global (export "global") (mut funcref) (ref.null func))
          (func $answer (export "answer") (result i32) i32.const 42)
          (elem (table 0) (i32.const 0) func $answer)
          (func (export "call") (param i32) (result i32)
            local.get 0
            call_indirect (type $ret))
          (func (export "store") (param i32 funcref)
            local.get 0
            local.get 1
            table.set))
        """

    static func instantiate(_ store: Store) throws -> Instance {
        try parseWasm(
            bytes: wat2wasm(tableModule, features: [.referenceTypes, .functionReferences]),
            features: [.referenceTypes, .functionReferences]
        ).instantiate(store: store)
    }

    @Test
    func functionInstalledInTableIsCalled() throws {
        let store = Store(engine: Engine())
        let instance = try Self.instantiate(store)
        let other = try parseWasm(
            bytes: wat2wasm(#"(module (func (export "f") (result i32) i32.const 7))"#)
        ).instantiate(store: store)
        let f = try #require(other.exports[function: "f"])
        let table = try #require(instance.exports[table: "table"])

        table[1] = .function(f)

        #expect(table[1] == .function(f))
        #expect(try instance.exports[function: "call"]!([.i32(1)]) == [.i32(7)])
    }

    @Test
    func hostFunctionSetInTableIsCalled() throws {
        let store = Store(engine: Engine())
        let instance = try Self.instantiate(store)
        let host = Function(store: store, parameters: [], results: [.i32]) { _, _ in [.i32(9)] }
        let table = try #require(instance.exports[table: "table"])

        try table.set(1, to: .function(host))

        #expect(try instance.exports[function: "call"]!([.i32(1)]) == [.i32(9)])
    }

    @Test
    func functionPassedAsArgumentIsCalled() throws {
        let store = Store(engine: Engine())
        let instance = try Self.instantiate(store)
        let host = Function(store: store, parameters: [], results: [.i32]) { _, _ in [.i32(5)] }

        try instance.exports[function: "store"]!([.i32(1), .ref(.function(host))])

        #expect(try instance.exports[function: "call"]!([.i32(1)]) == [.i32(5)])
    }

    @Test
    func referenceReadFromGuestIsTheExportedFunction() throws {
        let store = Store(engine: Engine())
        let instance = try Self.instantiate(store)
        let answer = try #require(instance.exports[function: "answer"])
        let table = try #require(instance.exports[table: "table"])

        #expect(table[0] == .function(answer))
        guard case .function(let function?) = table[0] else {
            Issue.record("expected a function in table[0]")
            return
        }
        #expect(try function() == [.i32(42)])
    }

    @Test
    func globalHoldsFunction() throws {
        let store = Store(engine: Engine())
        let instance = try Self.instantiate(store)
        let answer = try #require(instance.exports[function: "answer"])
        let global = try #require(instance.exports[global: "global"])

        try global.assign(.ref(.function(answer)))

        #expect(global.value == .ref(.function(answer)))
        #expect(throws: (any Error).self) { try global.assign(.ref(.extern(1))) }
    }

    @Test
    func tableSetChecksIndexAndType() throws {
        let store = Store(engine: Engine())
        let instance = try Self.instantiate(store)
        let table = try #require(instance.exports[table: "table"])
        let typed = try #require(instance.exports[table: "typed"])
        let answer = try #require(instance.exports[function: "answer"])
        let wrongSignature = Function(store: store, parameters: [.i32], results: [.i32]) { _, args in args }

        #expect(throws: (any Error).self) { try table.set(2, to: .function(answer)) }
        #expect(throws: (any Error).self) { try table.set(-1, to: .function(nil)) }
        // An extern value in a funcref table would be taken for a function's address.
        #expect(throws: (any Error).self) { try table.set(0, to: .extern(1)) }
        // A typed table's elements are called without checking their type.
        #expect(throws: (any Error).self) { try typed.set(0, to: .function(wrongSignature)) }
        try typed.set(0, to: .function(answer))
        #expect(typed[0] == .function(answer))
    }

    @Test
    func hostFunctionResultIsChecked() throws {
        let store = Store(engine: Engine())
        let returnsExtern = Function(store: store, parameters: [], results: [.ref(.funcRef)]) { _, _ in
            [.ref(.extern(1))]
        }
        let returnsExternRaw = Function(store: store, parameters: [], results: [.ref(.funcRef)]) { _, _, results in
            results[0] = .ref(.extern(1))
        }
        let module = try parseWasm(
            bytes: wat2wasm(
                """
                (module
                  (import "env" "f" (func $f (result funcref)))
                  (import "env" "g" (func $g (result funcref)))
                  (func (export "f") (result funcref) call $f)
                  (func (export "g") (result funcref) call $g))
                """))
        let instance = try module.instantiate(
            store: store, imports: ["env": ["f": returnsExtern, "g": returnsExternRaw]])

        #expect(throws: (any Error).self) { try returnsExtern() }
        #expect(throws: (any Error).self) { try instance.exports[function: "f"]!() }
        #expect(throws: (any Error).self) { try instance.exports[function: "g"]!() }
    }

    @Test
    func referenceKeepsItsStoreAlive() throws {
        weak var weakStore: Store?
        var reference: Reference? = nil
        do {
            let store = Store(engine: Engine())
            weakStore = store
            let instance = try Self.instantiate(store)
            reference = try #require(instance.exports[table: "table"])[0]
        }
        #expect(weakStore != nil)
        guard case .function(let function?) = reference else {
            Issue.record("expected a function reference")
            return
        }
        #expect(try function() == [.i32(42)])
    }

    @Test
    func equalityIsPerFunctionAndStore() throws {
        let store = Store(engine: Engine())
        let a = Function(store: store, parameters: []) { _, _ in [] }
        let b = Function(store: store, parameters: []) { _, _ in [] }

        #expect(Reference.function(a) == .function(a))
        #expect(Reference.function(a) != .function(b))
        #expect(Reference.function(a) != .function(nil))
    }

    #if os(macOS) || os(Linux) || os(Windows) || os(FreeBSD)
        /// Whether an exit test stopped at the store check, rather than failing
        /// some other way, such as by throwing while it set up.
        static func stoppedForAnotherStore(_ result: ExitTest.Result?) -> Bool {
            guard let result else { return false }
            return String(decoding: result.standardErrorContent, as: UTF8.self)
                .contains("used in a store other than its own")
        }

        @Test
        func functionOfAnotherStoreInTableStops() async {
            let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
                let engine = Engine()
                let store = Store(engine: engine)
                let other = Function(store: Store(engine: engine), parameters: [], results: [.i32]) { _, _ in [.i32(1)] }
                let table = try ReferenceTests.instantiate(store).exports[table: "table"]!
                try table.set(1, to: .function(other))
            }
            #expect(Self.stoppedForAnotherStore(result))
        }

        @Test
        func functionOfAnotherStoreInGlobalStops() async {
            let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
                let engine = Engine()
                let store = Store(engine: engine)
                let other = Function(store: Store(engine: engine), parameters: []) { _, _ in [] }
                let global = try ReferenceTests.instantiate(store).exports[global: "global"]!
                try global.assign(.ref(.function(other)))
            }
            #expect(Self.stoppedForAnotherStore(result))
        }

        @Test
        func functionOfAnotherStoreAsArgumentStops() async {
            let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
                let engine = Engine()
                let store = Store(engine: engine)
                let other = Function(store: Store(engine: engine), parameters: [], results: [.i32]) { _, _ in [.i32(1)] }
                let instance = try ReferenceTests.instantiate(store)
                try instance.exports[function: "store"]!([.i32(1), .ref(.function(other))])
            }
            #expect(Self.stoppedForAnotherStore(result))
        }

        @Test
        func functionOfAnotherStoreAsHostResultStops() async {
            let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
                let engine = Engine()
                let store = Store(engine: engine)
                let other = Function(store: Store(engine: engine), parameters: []) { _, _ in [] }
                let host = Function(store: store, parameters: [], results: [.ref(.funcRef)]) { _, _ in
                    [.ref(.function(other))]
                }
                try host()
            }
            #expect(Self.stoppedForAnotherStore(result))
        }
    #endif
}
