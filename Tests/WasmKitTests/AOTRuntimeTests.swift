import Testing
import WAT

@_spi(AOT) @testable import WasmKit

/// The runtime side of ahead-of-time compiled functions, driven by native bodies written by hand
/// the way `wasmkit aot` generates them: the stripped module keeps a trapping placeholder for each
/// precompiled function and lists its link-table values, and the native body reads its parameters
/// from, and writes its results to, the slots `FrameHeaderLayout` assigns them.
@Suite
struct AOTRuntimeTests {
    /// Function indices in `wat`: 0 is the imported `host.log`.
    static let wat = """
        (module
          (import "host" "log" (func $log (param i32)))
          (memory (export "mem") 1)
          (global $g (mut i32) (i32.const 10))
          (func $aot_add (export "aot_add") (param i32 i32) (result i32) unreachable)
          (func $interp_calls_aot (export "interp_calls_aot") (param i32) (result i32)
            (call $aot_add (local.get 0) (i32.const 1)))
          (func $aot_calls_interp (export "aot_calls_interp") (param i32) (result i32) unreachable)
          (func $interp_double_and_grow (param i32) (result i32)
            (drop (memory.grow (i32.const 1)))
            (i32.mul (local.get 0) (i32.const 2)))
          (func $aot_div (export "aot_div") (param i32 i32) (result i32) unreachable)
          (func $interp_trap unreachable)
          (func $aot_calls_trap (export "aot_calls_trap") unreachable)
          (func $aot_guarded (export "aot_guarded") (param i32) (result i32) unreachable)
        )
        """

    /// The holes of each precompiled function, as the stripped module lists them.
    static let holes: [UInt32: [AOTHole]] = [
        1: [],
        // $interp_double_and_grow, $log and $g.
        3: [AOTHole(kind: .function, value: 4), AOTHole(kind: .function, value: 0), AOTHole(kind: .global, value: 0)],
        5: [],
        // $interp_trap.
        7: [AOTHole(kind: .function, value: 6)],
        8: [],
    ]

    /// What each function's code relies on about its holes, as the generator would have
    /// computed it from the original module.
    static func linkage(_ index: UInt32) -> UInt64 {
        let module = try! parseWasm(bytes: try! wat2wasm(wat))
        return module.aotLinkage(of: holes[index]!, guardsMemory: false)!
    }

    /// The native bodies of `$aot_add` (1), `$aot_calls_interp` (3), `$aot_div` (5) and
    /// `$aot_calls_trap` (7).
    enum Handwritten: PrecompiledCode {
        static var identity: UInt64 { 1 }
        static var chargesFuel: Bool { false }
        static func function(_ index: UInt32, links: Range<Int>, _ entry: @escaping AOTEntry) -> PrecompiledFunction {
            PrecompiledFunction(
                index: index, shape: 0, size: 0, linkage: linkage(index), links: links, directCalls: [], entry: entry)
        }
        static var functions: [PrecompiledFunction] {
            _ = AOTABI.v2
            return [
                function(1, links: 0..<0) { c, frame in
                    // (i32, i32) -> i32: header size 5, parameters at -5 and -4, result at -5.
                    let a = UInt32(truncatingIfNeeded: frame[-5])
                    let b = UInt32(truncatingIfNeeded: frame[-4])
                    frame[-5] = UInt64(a &+ b)
                },
                function(3, links: 0..<3) { c, frame in
                    // (i32) -> i32: header size 4, parameter and result at -4.
                    let x = UInt32(truncatingIfNeeded: frame[-4])
                    // $interp_double_and_grow (4) grows memory 0 to two pages.
                    let doubled = UInt32(
                        truncatingIfNeeded: try c.call(Int(c.link(0)), frameHeaderSize: 4) { $0[0] = UInt64(x) }[0])
                    // Only in bounds once the memory has grown.
                    try c.memory.store(65536, offset: 100, doubled)
                    let stored = try c.memory.load(65536, offset: 100, as: UInt32.self)
                    _ = try c.call(Int(c.link(1)), frameHeaderSize: 4) { $0[0] = UInt64(stored) }
                    let g = UInt32(truncatingIfNeeded: c.linkedGlobal(2).pointee)
                    c.linkedGlobal(2).pointee = UInt64(g &+ 1)
                    frame[-4] = UInt64(stored &+ g &+ c.memorySize())
                },
                function(5, links: 3..<3) { c, frame in
                    let a = UInt32(truncatingIfNeeded: frame[-5])
                    let b = UInt32(truncatingIfNeeded: frame[-4])
                    frame[-5] = UInt64(try AOTOps.i32DivS(a, b))
                },
                function(7, links: 3..<4) { c, frame in
                    _ = try c.call(Int(c.link(3)), frameHeaderSize: 3) { _ in }
                },
            ]
        }
    }

    /// The native body of `$aot_guarded` (8), which loads without a software bounds check the
    /// way code generated with `--guarded-memory` does.
    enum Guarded: PrecompiledCode {
        static var identity: UInt64 { 2 }
        static var chargesFuel: Bool { false }
        static var requiresGuardedMemory: Bool { true }
        static var functions: [PrecompiledFunction] {
            [
                PrecompiledFunction(index: 8, shape: 0, size: 0, linkage: linkage(8), links: 0..<0, directCalls: []) { c, frame in
                    let address = UInt32(truncatingIfNeeded: frame[-4])
                    frame[-4] = UInt64(c.memory.loadGuarded(address, offset: 0, as: UInt32.self))
                }
            ]
        }
    }

    /// The module with the `wasmkit.aot` section appended, as `wasmkit aot` writes it for the code
    /// named `identity` with `functions`.
    static func strippedModule(identity: UInt64, functions: [UInt32]) throws -> [UInt8] {
        var bytes = try wat2wasm(wat)
        let name = Array("wasmkit.aot".utf8)
        let payload = StrippedModuleListing(identity: identity, functions: functions.map { ($0, holes[$0]!) }).bytes
        bytes += [0, UInt8(1 + name.count + payload.count), UInt8(name.count)] + name + payload
        return bytes
    }

    static func strippedModule() throws -> [UInt8] {
        try strippedModule(identity: Handwritten.identity, functions: [1, 3, 5, 7])
    }

    static func instantiate(logged: @escaping (UInt32) -> Void = { _ in }) throws -> (Store, Instance) {
        let module = try parseWasm(bytes: try strippedModule(), precompiled: Handwritten.self)
        let store = Store(engine: Engine())
        let log = Function(store: store, parameters: [.i32]) { _, arguments in
            logged(arguments[0].i32)
            return []
        }
        let instance = try module.instantiate(store: store, imports: ["host": ["log": log]])
        return (store, instance)
    }

    @Test func hostCallsNativeCode() throws {
        let (_, instance) = try Self.instantiate()
        #expect(try instance.exports[function: "aot_add"]!([.i32(2), .i32(3)]) == [.i32(5)])
    }

    @Test func interpretedCodeCallsNativeCode() throws {
        let (_, instance) = try Self.instantiate()
        #expect(try instance.exports[function: "interp_calls_aot"]!([.i32(41)]) == [.i32(42)])
    }

    @Test func nativeCodeCallsInterpretedAndHostCode() throws {
        var logged: [UInt32] = []
        let (_, instance) = try Self.instantiate { logged.append($0) }
        // 5 doubled, plus the global's 10, plus the two pages the interpreted callee grew to.
        #expect(try instance.exports[function: "aot_calls_interp"]!([.i32(5)]) == [.i32(22)])
        #expect(logged == [10])
        let memory = instance.exports[memory: "mem"]!
        #expect(memory.withUnsafeBufferPointer(offset: 65536 + 100, count: 1) { $0[0] } == 10)
        // The global was written back, and the memory grew by another page.
        #expect(try instance.exports[function: "aot_calls_interp"]!([.i32(1)]) == [.i32(16)])
    }

    @Test func nativeCodeTraps() throws {
        let (_, instance) = try Self.instantiate()
        let error = try #require(throws: Trap.self) {
            try instance.exports[function: "aot_div"]!([.i32(1), .i32(0)])
        }
        #expect(error.reason.description == "integer divide by zero")
    }

    @Test func trapInInterpretedCalleePropagatesThroughNativeCode() throws {
        let (_, instance) = try Self.instantiate()
        let error = try #require(throws: Trap.self) {
            try instance.exports[function: "aot_calls_trap"]!([])
        }
        #expect(error.reason.description == "unreachable")
    }

    static func instantiateGuarded(configuration: EngineConfiguration = EngineConfiguration()) throws -> Instance {
        let bytes = try strippedModule(identity: Guarded.identity, functions: [8])
        let module = try parseWasm(bytes: bytes, precompiled: Guarded.self)
        let store = Store(engine: Engine(configuration: configuration))
        let log = Function(store: store, parameters: [.i32]) { _, _ in [] }
        return try module.instantiate(store: store, imports: ["host": ["log": log]])
    }

    /// An access a guarded body does not check in software reaches the guard pages, where the
    /// trap guard turns the fault into the trap the checked form would have thrown.
    @Test func guardedAccessOutOfBoundsTraps() throws {
        // Without the reservation the code cannot be loaded at all, which the next test covers.
        guard Engine().configuration.memoryBoundsChecking == .mprotect else { return }
        let instance = try Self.instantiateGuarded()
        #expect(try instance.exports[function: "aot_guarded"]!([.i32(0)]) == [.i32(0)])
        let error = try #require(throws: Trap.self) {
            try instance.exports[function: "aot_guarded"]!([.i32(1 << 20)])
        }
        #expect(error.reason.description == "out of bounds memory access")
    }

    @Test func rejectsGuardedCodeInAnEngineWithoutGuardPages() throws {
        let error = try #require(throws: WasmKitError.self) {
            _ = try Self.instantiateGuarded(configuration: EngineConfiguration(memoryBoundsChecking: .software))
        }
        #expect(error.description.contains("guard pages"))
    }

    @Test func rejectsStrippedModuleOfOtherCode() throws {
        let bytes = try Self.strippedModule(identity: Guarded.identity, functions: [1, 3, 5, 7])
        #expect(throws: WasmKitError.self) {
            _ = try parseWasm(bytes: bytes, precompiled: Handwritten.self)
        }
    }

    @Test func rejectsStrippedModuleWithoutItsCode() throws {
        #expect(throws: WasmKitError.self) {
            _ = try parseWasm(bytes: try Self.strippedModule())
        }
    }
}
