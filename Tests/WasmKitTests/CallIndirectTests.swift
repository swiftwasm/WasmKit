import Testing
import WAT

@testable import WasmKit

/// Tests for the `call_indirect` fast path.
///
/// The handler resolves the callee itself instead of going through a generic
/// helper: it reads the table entity whose address the translator baked into the
/// immediate, indexes a flat funcref buffer, checks the interned type id, checks
/// the callee's code state, and lays out the frame inline. Each of those steps
/// has a trap or a cold branch behind it, and every one of them is exercised
/// here under both threading models and both compilation modes.
@Suite
struct CallIndirectTests {

    static func stores(_ body: (Store) throws -> Void) throws {
        for model in [EngineConfiguration.ThreadingModel.direct, .token] {
            for compilation in [EngineConfiguration.CompilationMode.lazy, .eager] {
                let store = Store(
                    engine: Engine(
                        configuration: EngineConfiguration(
                            threadingModel: model, compilationMode: compilation
                        )))
                try body(store)
            }
        }
    }

    static func instantiate(_ wat: String, store: Store, imports: Imports = Imports()) throws -> Instance {
        try parseWasm(bytes: wat2wasm(wat)).instantiate(store: store, imports: imports)
    }

    /// A table whose entries are only reached indirectly, so under lazy
    /// compilation the callee is still uncompiled the first time it is called.
    static let basicWat = """
        (module
            (type $unary (func (param i32) (result i32)))
            (type $nullary (func (result i32)))
            (table 4 funcref)
            (elem (i32.const 1) $double $triple)
            (func $double (type $unary) (i32.mul (local.get 0) (i32.const 2)))
            (func $triple (type $unary) (i32.mul (local.get 0) (i32.const 3)))
            (func $nullary (type $nullary) (i32.const 7))
            (func (export "call") (param i32 i32) (result i32)
                (call_indirect (type $unary) (local.get 1) (local.get 0)))
            (func (export "call_nullary") (param i32) (result i32)
                (call_indirect (type $nullary) (local.get 0)))
            (func (export "set") (param i32 i32)
                (table.set (local.get 0) (ref.func $triple))
                (drop (local.get 1)))
            (func (export "grow") (result i32)
                (table.grow (ref.func $double) (i32.const 2)))
            (func (export "size") (result i32) (table.size))
        )
        """

    /// The first indirect call in lazy mode reaches a function that has never
    /// been compiled: the handler must take its cold compile branch and then
    /// re-dispatch itself, not fall through with a garbage instruction sequence.
    @Test
    func callsAFunctionThatHasNotBeenCompiledYet() throws {
        try Self.stores { store in
            let instance = try Self.instantiate(Self.basicWat, store: store)
            let call = try #require(instance.exports[function: "call"])
            // Entry 1 is `$double`, entry 2 is `$triple`; neither is reachable
            // by a direct call, so lazy mode has not compiled either.
            #expect(try call([.i32(1), .i32(21)]) == [.i32(42)])
            #expect(try call([.i32(2), .i32(21)]) == [.i32(63)])
            // ... and the second time round, now that they are compiled.
            #expect(try call([.i32(1), .i32(21)]) == [.i32(42)])
        }
    }

    @Test
    func trapsOnANullEntry() throws {
        try Self.stores { store in
            let instance = try Self.instantiate(Self.basicWat, store: store)
            let call = try #require(instance.exports[function: "call"])
            // Entries 0 and 3 were never initialised by the element segment.
            #expect(throws: Trap.self) { try call([.i32(0), .i32(1)]) }
            #expect(throws: Trap.self) { try call([.i32(3), .i32(1)]) }
        }
    }

    @Test
    func trapsOnAnOutOfBoundsIndex() throws {
        try Self.stores { store in
            let instance = try Self.instantiate(Self.basicWat, store: store)
            let call = try #require(instance.exports[function: "call"])
            #expect(throws: Trap.self) { try call([.i32(4), .i32(1)]) }
            // 0xFFFFFFFF: zero-extended to a huge offset, not a negative one.
            #expect(throws: Trap.self) { try call([.i32(0xFFFF_FFFF), .i32(1)]) }
        }
    }

    @Test
    func trapsOnATypeMismatch() throws {
        try Self.stores { store in
            let instance = try Self.instantiate(Self.basicWat, store: store)
            let callNullary = try #require(instance.exports[function: "call_nullary"])
            // Entry 1 is `(i32) -> i32`, called through a `() -> i32` signature.
            #expect(throws: Trap.self) { try callNullary([.i32(1)]) }
        }
    }

    /// The table entity's address is baked into the immediate, but its contents
    /// are not: an entry written after translation must be visible, and so must
    /// the buffer a `table.grow` moved the elements into.
    @Test
    func seesEntriesWrittenAfterTranslation() throws {
        try Self.stores { store in
            let instance = try Self.instantiate(Self.basicWat, store: store)
            let call = try #require(instance.exports[function: "call"])
            let set = try #require(instance.exports[function: "set"])
            let grow = try #require(instance.exports[function: "grow"])
            let size = try #require(instance.exports[function: "size"])

            // Compile the call site and slot 1's callee first, so the change
            // below cannot be masked by a first-call effect.
            #expect(try call([.i32(1), .i32(10)]) == [.i32(20)])

            // `table.set` overwrites slot 1 with `$triple`.
            _ = try set([.i32(1), .i32(0)])
            #expect(try call([.i32(1), .i32(10)]) == [.i32(30)])

            // `table.grow` reallocates the element buffer; the baked table
            // address still has to find the new one, and the new slots are
            // filled with `$double`.
            #expect(try size() == [.i32(4)])
            #expect(try grow() == [.i32(4)])
            #expect(try size() == [.i32(6)])
            #expect(try call([.i32(4), .i32(10)]) == [.i32(20)])
            #expect(try call([.i32(5), .i32(10)]) == [.i32(20)])
            // The entries that were there before the grow survived the move.
            #expect(try call([.i32(1), .i32(10)]) == [.i32(30)])
            #expect(try call([.i32(2), .i32(10)]) == [.i32(30)])
            // And the still-null slots still trap.
            #expect(throws: Trap.self) { try call([.i32(0), .i32(1)]) }
            #expect(throws: Trap.self) { try call([.i32(6), .i32(1)]) }
        }
    }

    /// A host function reached through a table takes the handler's non-wasm
    /// branch, which cannot lay out a guest frame.
    @Test
    func callsAHostFunctionThroughATable() throws {
        try Self.stores { store in
            let table = try Table(store: store, type: TableType(elementType: .funcRef, limits: Limits(min: 2)))
            let host = Function(store: store, parameters: [.i32], results: [.i32]) { _, args in
                [.i32(args[0].i32 &+ 1)]
            }
            table[0] = .function(host.handle.bitPattern)
            var imports = Imports()
            imports.define(module: "env", name: "table", table)
            let instance = try Self.instantiate(
                """
                (module
                    (type $unary (func (param i32) (result i32)))
                    (import "env" "table" (table 2 funcref))
                    (func (export "call") (param i32 i32) (result i32)
                        (call_indirect (type $unary) (local.get 1) (local.get 0)))
                )
                """, store: store, imports: imports)
            let call = try #require(instance.exports[function: "call"])
            #expect(try call([.i32(0), .i32(41)]) == [.i32(42)])
            // A wrong signature through the host entry still traps ...
            #expect(throws: Trap.self) { try call([.i32(1), .i32(1)]) }
        }
    }
}

/// `call_indirect` across an instance boundary, through an imported table.
///
/// The handler compares the callee's instance against the caller's instance --
/// which the translator bakes into the immediate -- and only switches `md`/`ms`
/// when they differ. Getting that comparison or the saved-PC restore flag wrong
/// leaves the caller running against the *callee's* linear memory, which is the
/// bug class issue 004 found on the return side.
@Suite
struct CrossInstanceCallIndirectTests {

    /// One page of memory, and a function that writes into it.
    static let calleeWat = """
        (module
            (memory (export "mem") 1)
            (table (export "table") 2 funcref)
            (elem (i32.const 0) $poke $grow)
            (func $poke (result i32)
                (i32.store (i32.const 0) (i32.const 0xBBBB))
                (i32.const 1))
            (func $grow (result i32)
                (i32.store (i32.const 0) (i32.const 0xCCCC))
                (drop (memory.grow (i32.const 1)))
                (i32.const 2))
        )
        """

    /// Two pages, so a store at 0x18000 is in bounds here and out of bounds in
    /// the callee.
    static let callerWat = """
        (module
            (type $nullary (func (result i32)))
            (import "callee" "table" (table 2 funcref))
            (memory (export "mem") 2)
            (func (export "storeAfterCall") (param i32) (result i32)
                (drop (call_indirect (type $nullary) (local.get 0)))
                (i32.store (i32.const 0) (i32.const 0xAAAA))
                (i32.load (i32.const 0)))
            (func (export "storeHighAfterCall") (param i32) (result i32)
                (drop (call_indirect (type $nullary) (local.get 0)))
                (i32.store (i32.const 0x18000) (i32.const 0x1234))
                (i32.load (i32.const 0x18000)))
        )
        """

    static func withInstances(_ body: (_ caller: Instance, _ callee: Instance) throws -> Void) throws {
        for model in [EngineConfiguration.ThreadingModel.direct, .token] {
            for compilation in [EngineConfiguration.CompilationMode.lazy, .eager] {
                let store = Store(
                    engine: Engine(
                        configuration: EngineConfiguration(
                            threadingModel: model, compilationMode: compilation
                        )))
                let callee = try parseWasm(bytes: wat2wasm(calleeWat)).instantiate(store: store)
                var imports = Imports()
                imports.define(module: "callee", callee.exports)
                let caller = try parseWasm(bytes: wat2wasm(callerWat)).instantiate(store: store, imports: imports)
                try body(caller, callee)
            }
        }
    }

    static func readI32(_ instance: Instance, at offset: UInt) throws -> UInt32 {
        let memory = try #require(instance.exports[memory: "mem"])
        return memory.withUnsafeBufferPointer(offset: offset, count: 4) {
            $0.loadUnaligned(as: UInt32.self).littleEndian
        }
    }

    /// The callee writes into its own memory; the caller's next store must go to
    /// the caller's memory.
    @Test
    func storeAfterCrossInstanceIndirectCallUsesCallerMemory() throws {
        try Self.withInstances { caller, callee in
            let result = try caller.exports[function: "storeAfterCall"]!([.i32(0)])
            #expect(result == [.i32(0xAAAA)])
            #expect(try Self.readI32(caller, at: 0) == 0xAAAA)
            #expect(try Self.readI32(callee, at: 0) == 0xBBBB)
        }
    }

    /// The bounds limit must come back too: 0x18000 is in bounds only for the
    /// caller's two-page memory.
    @Test
    func highStoreAfterCrossInstanceIndirectCallIsInBounds() throws {
        try Self.withInstances { caller, _ in
            let result = try caller.exports[function: "storeHighAfterCall"]!([.i32(0)])
            #expect(result == [.i32(0x1234)])
            #expect(try Self.readI32(caller, at: 0x18000) == 0x1234)
        }
    }

    /// Same, when the callee grew its own memory during the indirect call, so
    /// both `md` and `ms` moved inside it.
    @Test
    func highStoreAfterGrowingCrossInstanceIndirectCallIsInBounds() throws {
        try Self.withInstances { caller, callee in
            let result = try caller.exports[function: "storeHighAfterCall"]!([.i32(1)])
            #expect(result == [.i32(0x1234)])
            #expect(try Self.readI32(caller, at: 0x18000) == 0x1234)
            #expect(try Self.readI32(callee, at: 0) == 0xCCCC)
        }
    }
}
