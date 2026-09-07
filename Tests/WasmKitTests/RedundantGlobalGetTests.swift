import Testing
import WAT

@_spi(OnlyForCLI) @testable import WasmKit

/// Tests for issue 024: a `global.get g` that immediately follows a
/// `global.set g` reloads exactly what the store just wrote, so the translator
/// pushes the stored value back onto the value stack instead of emitting a
/// `globalGet`.
///
/// The store itself is always kept, so the global stays observable to the host,
/// to other instances sharing an imported global, and after a trap.
@Suite
struct RedundantGlobalGetTests {

    private static func dump(_ wat: String) throws -> String {
        try FusedCompareBranchTests.dump(wat)
    }

    private static func withInstances(
        _ wat: String, _ body: (Instance) throws -> Void
    ) throws {
        try FusedCompareBranchTests.withInstances(wat, body)
    }

    /// Number of `global.get` (scalar or v128) instructions left in a dump.
    private static func globalGetCount(_ text: String) -> Int {
        text.split(separator: "\n").filter { $0.contains("= global.get") }.count
    }

    /// Number of `global.set` instructions left in a dump.
    private static func globalSetCount(_ text: String) -> Int {
        text.split(separator: "\n").filter { $0.contains("global.set global:") }.count
    }

    // MARK: - The elision fires and is correct

    /// `global.set g <temporary>` then `global.get g`: the load is gone and the
    /// temporary the store read is what the `global.get` leaves on the stack.
    @Test
    func setThenGetIsElided() throws {
        let wat = """
            (module
                (global $g (mut i32) (i32.const 0))
                (func (export "run") (param $n i32) (result i32)
                    (global.set $g (i32.add (local.get $n) (i32.const 1)))
                    (global.get $g)
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(Self.globalGetCount(text) == 0, "expected no global.get, got: \(text)")
        #expect(Self.globalSetCount(text) == 1, "the store must be kept: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i32(41)]) == [.i32(42)])
            #expect(try run([.i32(0)]) == [.i32(1)])
            #expect(try run([.i32(UInt32(bitPattern: -1))]) == [.i32(0)])
        }
    }

    /// The stored value came from a local. The re-pushed value must be the
    /// local *alias* (as `local.get` produces), not a copy.
    @Test
    func setFromLocalThenGetIsElided() throws {
        let wat = """
            (module
                (global $g (mut i64) (i64.const 0))
                (func (export "run") (param $n i64) (result i64)
                    (global.set $g (local.get $n))
                    (global.get $g)
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(Self.globalGetCount(text) == 0, "expected no global.get, got: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i64(0x1234_5678_9ABC_DEF0)]) == [.i64(0x1234_5678_9ABC_DEF0)])
        }
    }

    /// A local re-pushed by the elision goes through the same preservation
    /// machinery as `local.get`: overwriting the local before the value is
    /// consumed must materialize the old value first.
    ///
    /// `n - 7`: the first operand is the value the elided `global.get` produced
    /// (the local's value at the store, i.e. `n`), the second is what the local
    /// holds afterwards.
    @Test
    func localSourceIsPreservedWhenTheLocalIsOverwritten() throws {
        let wat = """
            (module
                (global $g (mut i32) (i32.const 0))
                (func (export "run") (param $n i32) (result i32)
                    (local $t i32)
                    (local.set $t (local.get $n))
                    (global.set $g (local.get $t))
                    (global.get $g)
                    (local.set $t (i32.const 7))
                    (local.get $t)
                    (i32.sub)
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(Self.globalGetCount(text) == 0, "expected no global.get, got: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i32(10)]) == [.i32(3)])
            #expect(try run([.i32(0)]) == [.i32(UInt32(bitPattern: -7))])
        }
    }

    /// The stored value came from a constant slot; the elision re-pushes the
    /// constant reference.
    @Test
    func setFromConstThenGetIsElided() throws {
        let wat = """
            (module
                (global $g (mut i32) (i32.const 0))
                (func (export "run") (result i32)
                    (global.set $g (i32.const 42))
                    (global.get $g)
                )
                (func (export "peek") (result i32) (global.get $g))
            )
            """
        let text = try Self.dump(wat)
        // Only `peek`'s load survives.
        #expect(Self.globalGetCount(text) == 1, "expected one global.get, got: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            let peek = try #require(instance.exports[function: "peek"])
            #expect(try run([]) == [.i32(42)])
            #expect(try peek([]) == [.i32(42)], "the store must still have happened")
        }
    }

    /// The elided `global.get` leaves a *temporary* on the stack. Everything
    /// pushed afterwards -- including a whole callee frame -- must allocate
    /// above it, so the value survives to its use.
    @Test
    func temporarySourceSurvivesLaterStackUse() throws {
        let wat = """
            (module
                (global $g (mut i32) (i32.const 0))
                (func $helper (result i32) (i32.const 100))
                (func (export "run") (param $a i32) (result i32)
                    (global.set $g (i32.mul (local.get $a) (i32.const 3)))
                    (global.get $g)
                    (call $helper)
                    (i32.add)
                )
                (func (export "runNested") (param $a i32) (result i32)
                    (global.set $g (i32.mul (local.get $a) (i32.const 3)))
                    (global.get $g)
                    (block (result i32)
                        (i32.add (i32.const 1) (i32.const 2))
                    )
                    (i32.add)
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(Self.globalGetCount(text) == 0, "expected no global.get, got: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            let runNested = try #require(instance.exports[function: "runNested"])
            #expect(try run([.i32(5)]) == [.i32(115)])
            #expect(try runNested([.i32(5)]) == [.i32(18)])
        }
    }

    /// A `v128` global occupies two slots; the re-pushed temporary must be the
    /// same two-slot base the store read.
    @Test
    func v128GlobalSetThenGetIsElided() throws {
        let wat = """
            (module
                (global $g (mut v128) (v128.const i64x2 0 0))
                (func (export "run") (param $a i64) (result i64)
                    (global.set $g (i64x2.splat (local.get $a)))
                    (i64x2.extract_lane 1 (global.get $g))
                )
                (func (export "roundTrip") (param $a i64) (param $b i64) (result i64)
                    (global.set $g
                        (i64x2.replace_lane 1 (i64x2.splat (local.get $a)) (local.get $b)))
                    (global.get $g)
                    (i64x2.extract_lane 0)
                )
                (func (export "peekHigh") (result i64)
                    (i64x2.extract_lane 1 (global.get $g))
                )
            )
            """
        let text = try Self.dump(wat)
        // Only `peekHigh`'s load survives.
        #expect(
            text.split(separator: "\n").filter { $0.contains("= global.get.v128") }.count == 1,
            "expected only `peekHigh`'s global.get.v128, got: \(text)")
        #expect(
            text.split(separator: "\n").filter { $0.contains("global.set.v128") }.count == 2,
            "both stores must be kept: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            let roundTrip = try #require(instance.exports[function: "roundTrip"])
            let peekHigh = try #require(instance.exports[function: "peekHigh"])
            #expect(try run([.i64(0x0102_0304_0506_0708)]) == [.i64(0x0102_0304_0506_0708)])
            #expect(try roundTrip([.i64(7), .i64(9)]) == [.i64(7)])
            #expect(try peekHigh([]) == [.i64(9)], "the store must still have happened")
        }
    }

    // MARK: - The elision must not fire

    /// A pinned label between the store and the load means control can reach
    /// the load without having executed the store.
    @Test
    func labelBetweenStoreAndLoadBlocksTheElision() throws {
        let wat = """
            (module
                (global $g (mut i32) (i32.const 0))
                (func (export "run") (param $c i32) (param $n i32) (result i32)
                    (global.set $g (local.get $n))
                    (if (local.get $c)
                        (then (global.set $g (i32.const 7))))
                    (global.get $g)
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(Self.globalGetCount(text) == 1, "the load must survive: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i32(0), .i32(3)]) == [.i32(3)])
            #expect(try run([.i32(1), .i32(3)]) == [.i32(7)])
        }
    }

    /// The `counter-global` shape. The loop body's second `global.get` is
    /// elided; the one at the loop header is not, because the back edge pins a
    /// label there.
    @Test
    func loopHeaderLoadIsNotElided() throws {
        let wat = """
            (module
                (global $count (mut i32) (i32.const 0))
                (func (export "run") (param $n i32) (result i32)
                    (global.set $count (local.get $n))
                    (loop $continue
                        (br_if $continue
                            (global.set $count
                                (i32.sub (global.get $count) (i32.const 1)))
                            (global.get $count)))
                    (return (global.get $count))
                )
            )
            """
        let text = try Self.dump(wat)
        // The loop header's load and the one after the loop remain; the load
        // that reread the value the loop body had just stored is gone.
        #expect(Self.globalGetCount(text) == 2, "expected two global.get, got: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i32(1)]) == [.i32(0)])
            #expect(try run([.i32(1000)]) == [.i32(0)])
        }
    }

    /// A different global in between is a different store; the load must stay.
    @Test
    func storeToAnotherGlobalBlocksTheElision() throws {
        let wat = """
            (module
                (global $a (mut i32) (i32.const 0))
                (global $b (mut i32) (i32.const 0))
                (func (export "run") (param $n i32) (result i32)
                    (global.set $a (local.get $n))
                    (global.set $b (i32.const 5))
                    (global.get $a)
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(Self.globalGetCount(text) == 1, "the load must survive: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i32(11)]) == [.i32(11)])
        }
    }

    /// An imported function may write any global it can reach, so a call
    /// between the store and the load blocks the elision.
    @Test
    func hostCallBetweenStoreAndLoadBlocksTheElision() throws {
        let wat = """
            (module
                (import "env" "g" (global $g (mut i32)))
                (import "env" "bump" (func $bump))
                (func (export "run") (param $n i32) (result i32)
                    (global.set $g (local.get $n))
                    (call $bump)
                    (global.get $g)
                )
            )
            """
        for model in [EngineConfiguration.ThreadingModel.direct, .token] {
            let engine = Engine(configuration: EngineConfiguration(threadingModel: model))
            let store = Store(engine: engine)
            let global = try Global(
                store: store, type: GlobalType(mutability: .variable, valueType: .i32),
                value: .i32(0))
            let bump = Function(store: store, parameters: [], results: []) { _, _ in
                try global.assign(.i32(99))
                return []
            }
            let imports: Imports = ["env": ["g": global, "bump": bump]]
            let module = try parseWasm(bytes: try wat2wasm(wat))
            let instance = try module.instantiate(store: store, imports: imports)
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i32(3)]) == [.i32(99)], "the host's write must be observed")
        }
    }

    /// A guest call is just as opaque: the callee may write the global.
    @Test
    func guestCallBetweenStoreAndLoadBlocksTheElision() throws {
        let wat = """
            (module
                (global $g (mut i32) (i32.const 0))
                (func $poke (global.set $g (i32.const 77)))
                (func (export "run") (param $n i32) (result i32)
                    (global.set $g (local.get $n))
                    (call $poke)
                    (global.get $g)
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(Self.globalGetCount(text) == 1, "the load must survive: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i32(3)]) == [.i32(77)])
        }
    }

    // MARK: - The store is still observable

    /// Two instances sharing one imported mutable global: the elision must not
    /// drop the store, or the second instance would read a stale value.
    @Test
    func importedGlobalStaysSharedBetweenInstances() throws {
        let wat = """
            (module
                (import "env" "g" (global $g (mut i32)))
                (func (export "store") (param $n i32) (result i32)
                    (global.set $g (local.get $n))
                    (global.get $g)
                )
                (func (export "load") (result i32) (global.get $g))
            )
            """
        for model in [EngineConfiguration.ThreadingModel.direct, .token] {
            let engine = Engine(configuration: EngineConfiguration(threadingModel: model))
            let store = Store(engine: engine)
            let global = try Global(
                store: store, type: GlobalType(mutability: .variable, valueType: .i32),
                value: .i32(0))
            let imports: Imports = ["env": ["g": global]]
            let module = try parseWasm(bytes: try wat2wasm(wat))
            let a = try module.instantiate(store: store, imports: imports)
            let b = try module.instantiate(store: store, imports: imports)

            let aStore = try #require(a.exports[function: "store"])
            let bLoad = try #require(b.exports[function: "load"])
            #expect(try aStore([.i32(7)]) == [.i32(7)])
            #expect(try bLoad([]) == [.i32(7)], "the other instance must see the store")
            #expect(global.value == .i32(7), "the host must see the store")
        }
    }

    /// A trap after the elided load still leaves the stored value in the
    /// global.
    @Test
    func storeIsVisibleAfterATrap() throws {
        let wat = """
            (module
                (import "env" "g" (global $g (mut i32)))
                (func (export "run") (param $n i32)
                    (global.set $g (local.get $n))
                    (drop (global.get $g))
                    (unreachable)
                )
            )
            """
        for model in [EngineConfiguration.ThreadingModel.direct, .token] {
            let engine = Engine(configuration: EngineConfiguration(threadingModel: model))
            let store = Store(engine: engine)
            let global = try Global(
                store: store, type: GlobalType(mutability: .variable, valueType: .i32),
                value: .i32(0))
            let imports: Imports = ["env": ["g": global]]
            let module = try parseWasm(bytes: try wat2wasm(wat))
            let instance = try module.instantiate(store: store, imports: imports)
            let run = try #require(instance.exports[function: "run"])
            #expect(throws: (any Error).self) { try run([.i32(123)]) }
            #expect(global.value == .i32(123))
        }
    }

    /// The pattern in unreachable code must translate (and validate) without
    /// tripping the elision's slot bookkeeping.
    @Test
    func elisionInUnreachableCodeTranslates() throws {
        let wat = """
            (module
                (global $g (mut i32) (i32.const 0))
                (func (export "run") (result i32)
                    (i32.const 1)
                    (return)
                    (global.set $g (i32.const 2))
                    (drop (global.get $g))
                    (i32.const 3)
                )
            )
            """
        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([]) == [.i32(1)])
        }
    }
}
