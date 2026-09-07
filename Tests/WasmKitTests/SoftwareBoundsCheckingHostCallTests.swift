import Testing
import WAT

@testable import WasmKit

/// Regression tests for the direct-threaded interpreter entry point.
///
/// The direct-threaded handlers use the `swiftasynccall` (LLVM `swifttailcc`)
/// convention, which does not preserve x20/x22 on AArch64. When the entry
/// trampoline was a `static inline` C function inlined into Swift, the Swift
/// caller (`Execution.runDirectThreaded`) kept `&self.trap` live in x22 across
/// the call, so after the handler chain returned it read the trap slot through a
/// clobbered pointer: real traps were silently dropped and a garbage "error"
/// pointer picked up from the wasm value stack could be released/retained,
/// segfaulting. This path is only reachable when the trap-guard (mprotect)
/// branch is not taken, i.e. with `.software` bounds checking.
///
/// Note: the failure depends on register allocation, so it only reproduces in
/// optimized builds (`swift test -c release`). Debug builds keep `self` on the
/// stack and are unaffected.
@Suite
struct SoftwareBoundsCheckingHostCallTests {
    private static let watSource = """
        (module
          (import "env" "tick" (func $tick (result i32)))
          (memory (export "memory") 1)
          (func $leaf (param $i i32) (result i32)
            (i32.store (i32.and (local.get $i) (i32.const 0xffc)) (call $tick))
            (i32.load (i32.and (local.get $i) (i32.const 0xffc))))
          (func $mid (param $i i32) (result i32) (call $leaf (local.get $i)))
          (func $deep (param $i i32) (result i32) (call $mid (local.get $i)))
          (func $loopBody (param $n i32) (result i32)
            (local $i i32) (local $acc i32)
            (block $done
              (loop $loop
                (br_if $done (i32.ge_s (local.get $i) (local.get $n)))
                (local.set $acc (i32.add (local.get $acc) (call $deep (local.get $i))))
                (local.set $i (i32.add (local.get $i) (i32.const 1)))
                (br $loop)))
            (local.get $acc))
          (func (export "run") (param $n i32) (result i32)
            (call $loopBody (local.get $n)))
          (func (export "runThenTrap") (param $n i32) (result i32)
            (drop (call $loopBody (local.get $n)))
            (unreachable))
          (func (export "runThenOOB") (param $n i32) (result i32)
            (drop (call $loopBody (local.get $n)))
            (i32.load (i32.const 0x10000)))
        )
        """

    private struct Fixture {
        let instance: Instance
        let counter: Counter

        final class Counter: @unchecked Sendable {
            var value: Int32 = 0
        }
    }

    private static func makeFixture(
        threadingModel: EngineConfiguration.ThreadingModel,
        boundsChecking: EngineConfiguration.MemoryBoundsChecking
    ) throws -> Fixture {
        let engine = Engine(
            configuration: .init(
                threadingModel: threadingModel,
                memoryBoundsChecking: boundsChecking
            ))
        let store = Store(engine: engine)
        let counter = Fixture.Counter()
        let tick = Function(store: store, parameters: [], results: [.i32]) { _, _ in
            counter.value += 1
            return [.i32(UInt32(bitPattern: counter.value))]
        }
        let module = try parseWasm(bytes: wat2wasm(watSource))
        let instance = try module.instantiate(store: store, imports: ["env": ["tick": tick]])
        return Fixture(instance: instance, counter: counter)
    }

    static let configurations: [(EngineConfiguration.ThreadingModel, EngineConfiguration.MemoryBoundsChecking)] = [
        (.direct, .software),
        (.direct, .mprotect),
        (.token, .software),
    ]

    /// A guest that calls a host import from a deep call chain in a long loop must
    /// return the right value, and must not corrupt the interpreter's trap slot.
    @Test(arguments: configurations)
    func hostCallLoopReturnsCorrectResult(
        threadingModel: EngineConfiguration.ThreadingModel,
        boundsChecking: EngineConfiguration.MemoryBoundsChecking
    ) throws {
        let fixture = try Self.makeFixture(threadingModel: threadingModel, boundsChecking: boundsChecking)
        let run = try #require(fixture.instance.exports[function: "run"])
        let n: Int32 = 20_000
        let result = try run([.i32(UInt32(bitPattern: n))])
        // The host function returns 1, 2, 3, ... so the sum is n * (n + 1) / 2.
        let expected = UInt32(bitPattern: Int32(truncatingIfNeeded: Int64(n) * Int64(n + 1) / 2))
        #expect(result == [.i32(expected)])
        #expect(fixture.counter.value == n)
    }

    /// A trap raised after a host-call-heavy run must still be reported. With the
    /// clobbered trap slot the error was read from the wrong address, so the trap
    /// was either lost (execution "succeeded") or turned into a wild pointer.
    @Test(arguments: configurations)
    func trapAfterHostCallLoopIsReported(
        threadingModel: EngineConfiguration.ThreadingModel,
        boundsChecking: EngineConfiguration.MemoryBoundsChecking
    ) throws {
        let fixture = try Self.makeFixture(threadingModel: threadingModel, boundsChecking: boundsChecking)
        let runThenTrap = try #require(fixture.instance.exports[function: "runThenTrap"])
        #expect(throws: Trap.self) { try runThenTrap([.i32(2000)]) }

        let runThenOOB = try #require(fixture.instance.exports[function: "runThenOOB"])
        #expect(throws: Trap.self) { try runThenOOB([.i32(2000)]) }
    }
}
