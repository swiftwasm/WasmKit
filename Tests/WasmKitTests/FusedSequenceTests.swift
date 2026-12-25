import Testing
import WAT

@_spi(OnlyForCLI) @testable import WasmKit

/// Fused sequences replace the head slot of the first instruction of a run by a
/// handler that executes the whole run. Nothing a guest can observe may depend
/// on that, so the cases here run the same code with and without them.
@Suite struct FusedSequenceTests {
    private enum Outcome: Equatable, CustomStringConvertible {
        case values([Value])
        /// A trap, with where it was raised as an offset into the code of the
        /// function that raised it and the names on the backtrace.
        case trap(reason: String, site: Int?, frames: [String?])

        var description: String {
            switch self {
            case .values(let values): return "\(values)"
            case .trap(let reason, let site, let frames): return "trap(\(reason), at \(site.map(String.init) ?? "?"), \(frames))"
            }
        }
    }

    private struct Run {
        let outcomes: [Outcome]
        /// The number of fused sequences in the functions that ran.
        let fused: Int
    }

    private static func run(_ wat: String, _ calls: [(String, [Value])], nativeRegions: Bool) throws -> Run {
        var configuration = EngineConfiguration(threadingModel: .direct)
        configuration.nativeRegions = nativeRegions
        let store = Store(engine: Engine(configuration: configuration))
        let instance = try instantiateWat(wat, in: store)
        let compiled = { () -> [InstructionSequence] in
            instance.handle.functions.compactMap { function -> InstructionSequence? in
                function.isWasm ? function.wasm.code.instructionSequence : nil
            }
        }
        var outcomes: [Outcome] = []
        for (name, arguments) in calls {
            let function = try #require(instance.exports[function: name])
            do {
                outcomes.append(.values(try function(arguments)))
            } catch let trap as Trap {
                let site = trap.backtrace?.trapSite.flatMap { site -> Int? in
                    for sequence in compiled() {
                        let base = UInt(bitPattern: sequence.baseAddress)
                        let size = UInt(sequence.instructions.count * MemoryLayout<CodeSlot>.stride)
                        if site >= base && site <= base + size { return Int(site - base) }
                    }
                    return nil
                }
                outcomes.append(.trap(reason: "\(trap.reason)", site: site, frames: trap.backtrace?.symbols.map(\.name) ?? []))
            }
        }
        let handlers = Set(NativeRegionCatalog.fusedSequenceHeadSlots.map(\.handler))
        let fused = compiled().reduce(0) { $0 + $1.instructions.filter { handlers.contains($0) }.count }
        return Run(outcomes: outcomes, fused: fused)
    }

    /// Runs `calls` with and without fused sequences and expects the same outcomes.
    private static func expectSameOutcomes(
        _ wat: String, _ calls: [(String, [Value])], sourceLocation: SourceLocation = #_sourceLocation
    ) throws -> Run {
        let plain = try run(wat, calls, nativeRegions: false)
        let fused = try run(wat, calls, nativeRegions: true)
        #expect(plain.fused == 0, sourceLocation: sourceLocation)
        for (index, call) in calls.enumerated() {
            #expect(
                plain.outcomes[index] == fused.outcomes[index],
                "\(call.0)(\(call.1))", sourceLocation: sourceLocation)
        }
        return fused
    }

    private static func i32(_ value: Int32) -> Value { .i32(UInt32(bitPattern: value)) }

    #if arch(x86_64) || arch(arm64)
        /// The tables the generator emits agree: every sequence is found from the
        /// head slots of its members, and its handler reads as its first member.
        @Test func everySequenceIsMatched() throws {
            var widths: [OpcodeID: Int] = [:]
            for (opcode, width) in NativeRegionCatalog.fusedMemberWidths { widths[opcode] = width }
            let members = NativeRegionCatalog.fusedSequenceMembers
            let handlers = NativeRegionCatalog.fusedSequenceHeadSlots
            #expect(handlers.count == NativeRegionCatalog.fusedSequenceCount)
            #expect(Set(handlers.map(\.handler)).count == handlers.count)
            var cursor = 0
            for (handler, first) in handlers {
                let count = Int(members[cursor])
                let opcodes = members[(cursor + 1)...(cursor + count)].map { OpcodeID($0) }
                cursor += count + 1
                #expect(opcodes.first == first)
                var code: [CodeSlot] = []
                for opcode in opcodes {
                    let width = try #require(widths[opcode])
                    code.append(CodeSlot(Instruction.handler(opcodeID: opcode)))
                    code += Array(repeating: 0, count: width - 1)
                }
                code.withUnsafeMutableBufferPointer { buffer in
                    let entry = buffer.baseAddress!
                    #expect(NativeRegionCatalog.fusedSequenceHandler(at: entry, opcode: first, count: buffer.count) == handler)
                    // Without its last member, a sequence is at most a shorter one.
                    let shorter = NativeRegionCatalog.fusedSequenceHandler(
                        at: entry, opcode: first, count: buffer.count - widths[opcodes.last!]!)
                    #expect(shorter != handler)
                }
                #expect(Instruction.hasDirectThreadedOpcode(handler))
                #expect(
                    Instruction.opcode(ofHeadSlot: handler, threadingModel: .direct)
                        == Instruction.opcode(
                            ofHeadSlot: CodeSlot(Instruction.handler(opcodeID: first)), threadingModel: .direct))
            }
            #expect(cursor == members.count)
        }

        /// Straight-line code, loops whose back edges land inside a run, and
        /// conditional branches that leave a run early or fall through it.
        @Test func branchesIntoAndOutOfRuns() throws {
            let wat = """
                (module
                  (memory 1)
                  (global $g (mut i32) (i32.const 0))
                  (func (export "sum") (param $n i32) (result i32) (local $i i32) (local $acc i32) (local $p i32)
                    (local.set $p (i32.const 64))
                    (block $done
                      (loop $next
                        (br_if $done (i32.ge_u (local.get $i) (local.get $n)))
                        (i32.store (local.get $p) (local.get $i))
                        (i32.store offset=4 (local.get $p) (local.get $acc))
                        (local.set $acc (i32.add (i32.load (local.get $p)) (i32.load offset=4 (local.get $p))))
                        (if (i32.and (local.get $i) (i32.const 1))
                          (then (local.set $acc (i32.add (local.get $acc) (i32.const 3)))))
                        (local.set $p (i32.add (local.get $p) (i32.const 8)))
                        (local.set $i (i32.add (local.get $i) (i32.const 1)))
                        (br $next)))
                    (local.get $acc))
                  (func (export "select") (param i32 i32 i32) (result i32) (local i32 i32)
                    (local.set 3 (i32.add (local.get 0) (i32.const 7)))
                    (local.set 4 (i32.shl (local.get 1) (i32.const 2)))
                    (if (i32.eqz (local.get 2)) (then (return (local.get 3))))
                    (local.set 3 (i32.xor (local.get 3) (local.get 4)))
                    (if (i32.gt_s (local.get 2) (i32.const 10)) (then (return (i32.sub (local.get 3) (local.get 4)))))
                    (if (i32.lt_s (local.get 2) (i32.const 0)) (then (local.set 3 (i32.const -1))))
                    (global.set $g (i32.add (global.get $g) (local.get 3)))
                    (i32.add (local.get 3) (global.get $g)))
                  (func (export "table") (param i32 i32) (result i32) (local i32)
                    (local.set 2 (i32.add (local.get 1) (i32.const 1)))
                    (block $c (block $b (block $a
                      (br_table $a $b $c (i32.sub (local.get 0) (i32.const 1))))
                      (return (i32.add (local.get 2) (i32.const 100))))
                      (return (i32.add (local.get 2) (i32.const 200))))
                    (i32.mul (local.get 2) (i32.const 3)))
                  (func (export "wide") (param i64 i64) (result i64) (local i64 i64)
                    (local.set 2 (i64.extend_i32_u (i32.wrap_i64 (local.get 0))))
                    (local.set 3 (i64.shl (local.get 2) (i64.const 3)))
                    (i64.store (i32.const 128) (local.get 3))
                    (i64.store (i32.const 136) (i64.load (i32.const 128)))
                    (i64.add (i64.load (i32.const 136)) (i64.xor (local.get 1) (local.get 3)))))
                """
            var calls: [(String, [Value])] = []
            for n in [0, 1, 2, 3, 17, 100] as [Int32] { calls.append(("sum", [Self.i32(n)])) }
            for c in [0, 1, 5, 11, -3, 10] as [Int32] {
                for a in [0, 9, -20] as [Int32] { calls.append(("select", [Self.i32(a), Self.i32(a &* 3 &+ 1), Self.i32(c)])) }
            }
            for a in [0, 1, 2, 3, 4, -1] as [Int32] { calls.append(("table", [Self.i32(a), Self.i32(a &+ 5)])) }
            for a in [0, 1, 0x1_2345_6789, UInt64.max] as [UInt64] { calls.append(("wide", [.i64(a), .i64(~a)])) }
            let fused = try Self.expectSameOutcomes(wat, calls)
            // The code above is made of the most common instruction pairs there
            // are; a catalog that fuses none of them is broken.
            #expect(fused.fused > 0)
        }

        /// A member that traps stops the run where the plain instruction would:
        /// the earlier members have had their effect, the later ones none, and the
        /// trap is reported at the same place.
        @Test func trapsInsideRuns() throws {
            let wat = """
                (module
                  (memory 1 1)
                  (global $count (mut i32) (i32.const 0))
                  (func $load2 (param $p i32) (result i32)
                    (global.set $count (i32.add (global.get $count) (i32.const 1)))
                    (i32.add (i32.load (local.get $p)) (i32.load offset=4 (local.get $p))))
                  (func $store2 (param $p i32) (param $v i32)
                    (i32.store (local.get $p) (local.get $v))
                    (i32.store offset=4 (local.get $p) (local.get $v))
                    (global.set $count (i32.add (global.get $count) (i32.const 1))))
                  (func $divide (param i32 i32) (result i32) (local i32)
                    (local.set 2 (i32.add (local.get 0) (i32.const 1)))
                    (local.set 2 (i32.div_s (local.get 2) (local.get 1)))
                    (i32.add (local.get 2) (i32.const 1)))
                  (func (export "load2") (param i32) (result i32) (call $load2 (local.get 0)))
                  (func (export "store2") (param i32 i32) (call $store2 (local.get 0) (local.get 1)))
                  (func (export "divide") (param i32 i32) (result i32) (call $divide (local.get 0) (local.get 1)))
                  (func (export "peek") (param i32) (result i32) (i32.load8_u (local.get 0)))
                  (func (export "count") (result i32) (global.get $count)))
                """
            var calls: [(String, [Value])] = []
            // 65536 bytes: the second access of each pair is the one out of bounds
            // at 65529...65532, and both are from 65533.
            for p in [0, 65528, 65529, 65532, 65533, 65536, -1] as [Int32] {
                calls.append(("load2", [Self.i32(p)]))
                calls.append(("store2", [Self.i32(p), Self.i32(0x0102_0304)]))
                calls.append(("count", []))
            }
            for p in [65528, 65529, 65531, 65532, 65535] as [Int32] { calls.append(("peek", [Self.i32(p)])) }
            for (a, b) in [(7, 2), (7, 0), (Int32.max, 1), (Int32.min &+ 0, -1), (-2, -1)] as [(Int32, Int32)] {
                calls.append(("divide", [Self.i32(a), Self.i32(b)]))
            }
            _ = try Self.expectSameOutcomes(wat, calls)
        }
    #endif
}
