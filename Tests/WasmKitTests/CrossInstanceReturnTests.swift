import Testing
import WAT

@testable import WasmKit

/// Tests for the `md`/`ms` (current linear memory base and bound) bookkeeping
/// across calls and returns that cross a module instance boundary.
///
/// The engine keeps the default memory's base address (`md`) and bounds limit
/// (`ms`) in machine registers for the duration of a handler chain. They must be
/// switched when a call enters another instance, and switched *back to the
/// caller's* instance when that call returns. See `Execution.popFrame`.
@Suite
struct CrossInstanceReturnTests {

    /// The callee module: its own one-page memory plus functions that a caller
    /// in another instance invokes.
    static let calleeWat = """
        (module
            (memory (export "mem") 1)
            ;; Writes a marker into *this* instance's memory.
            (func (export "poke")
                (i32.store (i32.const 0) (i32.const 0xBBBB)))
            ;; Grows this instance's memory, so `ms` changes too.
            (func (export "grow") (result i32)
                (memory.grow (i32.const 1)))
        )
        """

    /// The caller module: a two-page memory, so a store past the callee's
    /// one-page memory is in bounds here and out of bounds there.
    static let callerWat = """
        (module
            (import "callee" "poke" (func $poke))
            (import "callee" "grow" (func $grow (result i32)))
            (memory (export "mem") 2)
            ;; After the cross-instance call returns, this store must land in
            ;; *this* instance's memory.
            (func (export "storeAfterCall") (result i32)
                (call $poke)
                (i32.store (i32.const 0) (i32.const 0xAAAA))
                (i32.load (i32.const 0)))
            ;; Offset 0x18000 (96 KiB) is in bounds for a two-page memory and out
            ;; of bounds for the callee's one-page memory, so a stale `ms` traps.
            (func (export "storeHighAfterCall") (result i32)
                (call $poke)
                (i32.store (i32.const 0x18000) (i32.const 0x1234))
                (i32.load (i32.const 0x18000)))
            ;; Same, but the callee grew its own memory during the call.
            (func (export "storeHighAfterGrowingCall") (result i32)
                (drop (call $grow))
                (i32.store (i32.const 0x18000) (i32.const 0x5678))
                (i32.load (i32.const 0x18000)))
        )
        """

    /// Instantiates the caller/callee pair under both threading models.
    static func withInstances(
        _ body: (_ caller: Instance, _ callee: Instance) throws -> Void
    ) throws {
        for model in [EngineConfiguration.ThreadingModel.direct, .token] {
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: model)))
            let calleeModule = try parseWasm(bytes: wat2wasm(calleeWat))
            let callee = try calleeModule.instantiate(store: store)
            var imports = Imports()
            imports.define(module: "callee", callee.exports)
            let callerModule = try parseWasm(bytes: wat2wasm(callerWat))
            let caller = try callerModule.instantiate(store: store, imports: imports)
            try body(caller, callee)
        }
    }

    /// Reads a little-endian `i32` straight out of the instance's own memory
    /// entity, bypassing `md`/`ms`.
    static func readI32(_ instance: Instance, at offset: UInt, _ name: String = "mem") throws -> UInt32 {
        let memory = try #require(instance.exports[memory: name])
        return memory.withUnsafeBufferPointer(offset: offset, count: 4) {
            $0.loadUnaligned(as: UInt32.self).littleEndian
        }
    }

    /// A store performed after returning from a function in another instance
    /// must go to the caller's memory, not the callee's.
    @Test
    func storeAfterCrossInstanceCallUsesCallerMemory() throws {
        try Self.withInstances { caller, callee in
            let result = try caller.exports[function: "storeAfterCall"]!()
            #expect(result == [.i32(0xAAAA)])

            // The caller's store must land in the caller's memory ...
            #expect(try Self.readI32(caller, at: 0) == 0xAAAA)
            // ... and must not have clobbered the callee's marker.
            #expect(try Self.readI32(callee, at: 0) == 0xBBBB)
        }
    }

    /// The bounds limit (`ms`) must also come back to the caller's: this store
    /// is in bounds for the caller's two-page memory but not for the callee's
    /// one-page memory.
    @Test
    func highStoreAfterCrossInstanceCallIsInBounds() throws {
        try Self.withInstances { caller, _ in
            let result = try caller.exports[function: "storeHighAfterCall"]!()
            #expect(result == [.i32(0x1234)])
            #expect(try Self.readI32(caller, at: 0x18000) == 0x1234)
        }
    }

    /// Same, when the callee grew *its own* memory during the call (so both
    /// `md` and `ms` changed inside the callee).
    @Test
    func highStoreAfterGrowingCrossInstanceCallIsInBounds() throws {
        try Self.withInstances { caller, _ in
            let result = try caller.exports[function: "storeHighAfterGrowingCall"]!()
            #expect(result == [.i32(0x5678)])
            #expect(try Self.readI32(caller, at: 0x18000) == 0x5678)
        }
    }
}
