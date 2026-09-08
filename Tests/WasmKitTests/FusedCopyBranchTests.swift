import Testing
import WAT

@_spi(OnlyForCLI) @testable import WasmKit

/// Tests for folding a `copyStack` into the branch that immediately follows it
/// (`brIfCopy` / `brIfNotCopy` / `brCopy`, issue 025).
///
/// Every block or branch edge that carries values materializes them with copies
/// emitted right before the branch, or as the tail of a landing pad the branch
/// is the only way out of. The copy is unconditional with respect to that
/// branch in both positions, so the pair collapses into one dispatch.
///
/// The `explore` printer renders the fused forms as
/// `<dest> = copy <source> ; br[_if[_not]] ...`, which is what these tests match
/// on.
@Suite
struct FusedCopyBranchTests {

    private static func dump(_ wat: String) throws -> String {
        try FusedCompareBranchTests.dump(wat)
    }

    private static func withInstances(
        _ wat: String, _ body: (Instance) throws -> Void
    ) throws {
        try FusedCompareBranchTests.withInstances(wat, body)
    }

    /// Number of standalone `copyStack`s in a dump (the fused forms print the
    /// copy too, so they have to be excluded explicitly).
    private static func standaloneCopies(_ text: String) -> Int {
        text.split(separator: "\n").count { $0.contains("= copy ") && !$0.contains(" ; br") }
    }

    // MARK: - The headline case

    /// `counter-param`: the loop parameter is materialized on the back edge by
    /// a copy that the `br_if` now performs itself, leaving two VM operations
    /// per iteration (`i32.sub` and the fused branch).
    @Test
    func counterParamLoopIsTwoOperations() throws {
        let wat = """
            (module
                (func (export "run") (param $n i32) (result i32)
                    (local.get $n)
                    (loop $continue (param i32) (result i32)
                        (i32.const 1)
                        (i32.sub)
                        (local.tee $n)
                        (local.get $n)
                        (br_if $continue)
                    )
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("; br_if reg:"), "back edge was not fused: \(text)")
        // The loop body: `i32.sub` and the fused branch, nothing else.
        let body = text.split(separator: "\n").filter { $0.contains("i32.sub") || $0.contains("; br_if") }
        #expect(body.count == 2, "loop body is not two operations: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            // The loop counts down to zero, so only positive inputs terminate quickly.
            #expect(try run([.i32(1)]) == [.i32(0)])
            #expect(try run([.i32(10)]) == [.i32(0)])
            #expect(try run([.i32(1000)]) == [.i32(0)])
        }
    }

    // MARK: - Aliasing between the copy's destination and the condition

    /// `local.set $x` / `local.get $x` / `br_if`: the branch tests the very slot
    /// the copy writes.
    ///
    /// The handler reads the condition *before* performing the copy, so the
    /// translator has to redirect the test at the copy's source. Getting that
    /// wrong reads the local's stale value, which this test detects by making
    /// the old and new values differ in truth (0 vs non-zero) both ways round.
    @Test
    func branchOnTheSlotTheCopyWrites() throws {
        let wat = """
            (module
                (func (export "run") (param $in i32) (result i32) (local $c i32)
                    (local.set $c (i32.const 7))
                    (block (result i32)
                        (i32.const 11)
                        (local.set $c (local.get $in))
                        (br_if 0 (local.get $c))
                        (drop)
                        (i32.const 22)
                    )
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("; br_if reg:"), "the local.set copy was not fused: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            // $c becomes 0: the branch must *not* be taken even though the slot
            // held 7 before the copy.
            #expect(try run([.i32(0)]) == [.i32(22)])
            // $c becomes non-zero: taken.
            #expect(try run([.i32(1)]) == [.i32(11)])
        }
    }

    /// The same aliasing, on the `if` (`brIfNotCopy`) side.
    @Test
    func ifOnTheSlotTheCopyWrites() throws {
        let wat = """
            (module
                (func (export "run") (param $in i32) (result i32) (local $c i32)
                    (local.set $c (i32.const 7))
                    (local.set $c (local.get $in))
                    (if (result i32) (local.get $c)
                        (then (i32.const 11))
                        (else (i32.const 22)))
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("; br_if_not reg:"), "the local.set copy was not fused: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i32(0)]) == [.i32(22)])
            #expect(try run([.i32(1)]) == [.i32(11)])
        }
    }

    // MARK: - The fall-through path must still see the pre-copy value

    /// A `br_if` whose target needs a real copy keeps its landing pad: the copy
    /// writes a slot the fall-through path still reads. Folding it into the
    /// *conditional* branch would run it on both paths; only the pad's own `br`
    /// may absorb it.
    @Test
    func fallThroughReadsThePreCopyValue() throws {
        let wat = """
            (module
                (func (export "run") (param $c i32) (result i32)
                    (block (result i32)
                        (i32.const 42)
                        (i32.const 24)
                        (local.get $c)
                        (br_if 0)
                        (drop)
                    )
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("br_if_not"), "landing pad was collapsed: \(text)")
        #expect(text.contains("; br "), "the pad's `br` did not absorb the copy: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i32(1)]) == [.i32(24)])
            // Not taken: 42 must still be in the block's result slot.
            #expect(try run([.i32(0)]) == [.i32(42)])
        }
    }

    // MARK: - Multiple values on one edge

    /// Two loop parameters swapped on the back edge: a parallel move. Only the
    /// last copy of the sequence may be folded into the branch, and it may only
    /// run after the earlier ones, or the swap loses a value.
    @Test
    func loopWithTwoSwappedParameters() throws {
        let wat = """
            (module
                (func (export "run") (param $n i32) (result i32)
                    (local $x i32) (local $y i32)
                    (i32.const 1)
                    (i32.const 2)
                    (loop $continue (param i32 i32) (result i32 i32)
                        ;; (a b) -> (b a)
                        (local.set $y)
                        (local.set $x)
                        (local.get $y)
                        (local.get $x)
                        (local.set $n (i32.sub (local.get $n) (i32.const 1)))
                        (br_if $continue (local.get $n))
                    )
                    (drop)
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("; br_if reg:"), "the back edge's last copy was not fused: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            // The pair starts as (1, 2) and is swapped once per iteration; the
            // result is the first of the two after `n` swaps.
            #expect(try run([.i32(1)]) == [.i32(2)])
            #expect(try run([.i32(2)]) == [.i32(1)])
            #expect(try run([.i32(3)]) == [.i32(2)])
            #expect(try run([.i32(10)]) == [.i32(1)])
        }
    }

    /// A `br` out of a nested block carrying two results: the deeper copy stays
    /// a `copyStack` and only the last one is folded into the `br`.
    @Test
    func multiValueBranchFoldsOnlyTheLastCopy() throws {
        let wat = """
            (module
                (func (export "run") (param $a i32) (param $b i32) (result i32 i32)
                    (block (result i32 i32)
                        (i32.const 99)
                        (block
                            (local.get $a)
                            (local.get $b)
                            (br 1)
                        )
                        (unreachable)
                    )
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("; br "), "the `br` did not absorb a copy: \(text)")
        #expect(Self.standaloneCopies(text) >= 1, "the deeper copy disappeared: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i32(3), .i32(4)]) == [.i32(3), .i32(4)])
            #expect(try run([.i32(UInt32(bitPattern: -1)), .i32(0)]) == [.i32(UInt32(bitPattern: -1)), .i32(0)])
        }
    }

    // MARK: - Sources that are locals and constants

    /// A loop parameter fed from a constant on the back edge: the copy reads the
    /// constant pool slot, which is still a copy and still foldable.
    @Test
    func loopParameterFromAConstant() throws {
        let wat = """
            (module
                (func (export "run") (param $n i32) (result i32)
                    (i32.const 0)
                    (loop $continue (param i32) (result i32)
                        (drop)
                        (local.set $n (i32.sub (local.get $n) (i32.const 1)))
                        (i32.const 5)
                        (br_if $continue (local.get $n))
                    )
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("; br_if reg:"), "the constant's copy was not fused: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i32(1)]) == [.i32(5)])
            #expect(try run([.i32(4)]) == [.i32(5)])
        }
    }

    /// A loop parameter fed from a local on the back edge.
    @Test
    func loopParameterFromALocal() throws {
        let wat = """
            (module
                (func (export "run") (param $n i32) (result i32) (local $acc i32)
                    (i32.const 0)
                    (loop $continue (param i32) (result i32)
                        (local.set $acc (i32.add (local.get $acc) (i32.const 3)))
                        (drop)
                        (local.set $n (i32.sub (local.get $n) (i32.const 1)))
                        (local.get $acc)
                        (br_if $continue (local.get $n))
                    )
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("; br_if reg:"), "the local's copy was not fused: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i32(1)]) == [.i32(3)])
            #expect(try run([.i32(5)]) == [.i32(15)])
        }
    }

    // MARK: - Nested loops

    @Test
    func nestedLoopsWithParameters() throws {
        let wat = """
            (module
                (func (export "run") (param $outer i32) (param $inner i32) (result i32)
                    (local $i i32) (local $j i32) (local $acc i32)
                    (local.set $i (local.get $outer))
                    (i32.const 0)
                    (loop $o (param i32) (result i32)
                        (local.set $j (local.get $inner))
                        (loop $i (param i32) (result i32)
                            (i32.add (i32.const 1))
                            (local.set $j (i32.sub (local.get $j) (i32.const 1)))
                            (br_if $i (local.get $j))
                        )
                        (local.set $i (i32.sub (local.get $i) (i32.const 1)))
                        (br_if $o (local.get $i))
                    )
                )
            )
            """
        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i32(1), .i32(1)]) == [.i32(1)])
            #expect(try run([.i32(3), .i32(4)]) == [.i32(12)])
            #expect(try run([.i32(5), .i32(2)]) == [.i32(10)])
        }
    }

    // MARK: - `if` / `else` / `br_table`

    /// `visitElse` jumps over the `else` arm with a `br` preceded by the copies
    /// that materialize the `then` arm's results.
    @Test
    func elseArmJumpAbsorbsTheThenResultCopy() throws {
        let wat = """
            (module
                (func (export "run") (param $c i32) (result i32)
                    (if (result i32) (local.get $c)
                        (then (i32.const 11))
                        (else (i32.const 22)))
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("; br "), "the `then` arm's jump did not absorb its copy: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i32(1)]) == [.i32(11)])
            #expect(try run([.i32(0)]) == [.i32(22)])
        }
    }

    /// Every `br_table` entry gets its own landing pad; each pad's `br` absorbs
    /// the last copy of that pad, and the table entry must still point at the
    /// head of the pad.
    @Test
    func brTablePadsAbsorbTheirCopies() throws {
        let wat = """
            (module
                (func (export "run") (param $i i32) (result i32)
                    (block $a (result i32)
                        (block $b (result i32)
                            (block $c (result i32)
                                (i32.const 10)
                                (i32.const 20)
                                (br_table $a $b $c (local.get $i))
                            )
                            (i32.const 1)
                            (i32.add)
                        )
                        (i32.const 2)
                        (i32.add)
                    )
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("; br "), "no `br_table` pad absorbed its copy: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            // 0 -> $a, carrying the top of the stack (20)
            #expect(try run([.i32(0)]) == [.i32(20)])
            // 1 -> $b, then + 2
            #expect(try run([.i32(1)]) == [.i32(22)])
            // 2 and the default -> $c, then + 1 and + 2
            #expect(try run([.i32(2)]) == [.i32(23)])
            #expect(try run([.i32(7)]) == [.i32(23)])
        }
    }

    // MARK: - The fusion must not fire across a label

    /// A copy that a label sits between and the branch must not be folded: on
    /// the path that enters at the label the copy never ran, and the fused form
    /// would run it.
    ///
    /// The loop header is pinned between the copy and the branch here, so the
    /// dump must still show a standalone copy before the loop.
    @Test
    func aLabelBetweenTheCopyAndTheBranchBlocksTheFusion() throws {
        let wat = """
            (module
                (func (export "run") (param $n i32) (result i32)
                    (local.get $n)
                    (loop $continue (param i32) (result i32)
                        (i32.const 1)
                        (i32.sub)
                        (local.tee $n)
                        (local.get $n)
                        (br_if $continue)
                    )
                )
            )
            """
        let text = try Self.dump(wat)
        // The entry-edge copy `reg:4 = copy reg:-4` sits immediately before the
        // pinned loop header and must survive as its own instruction.
        #expect(Self.standaloneCopies(text) >= 1, "the entry-edge copy was swallowed: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i32(3)]) == [.i32(0)])
        }
    }

    // MARK: - Exception handling

    /// A `br_if` out of a `try_table` unwinds handlers in its landing pad, so
    /// the pad ends in `catchHandlersEnd ; br` and the copy is not adjacent to
    /// the branch. The pad must be left alone.
    @Test
    func branchOutOfTryTableKeepsItsUnwind() throws {
        let wat = """
            (module
                (func (export "run") (param $c i32) (result i32)
                    (block $res (result i32)
                        (block $caught
                            (try_table (result i32) (catch_all $caught)
                                (i32.const 42)
                                (i32.const 24)
                                (br_if $res (local.get $c))
                                (drop)
                            )
                            (br $res)
                        )
                        (i32.const 0)
                    )
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("catchHandlersEnd") || text.contains("catch_handlers_end"), "no unwind emitted: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i32(1)]) == [.i32(24)])
            #expect(try run([.i32(0)]) == [.i32(42)])
        }
    }

    // MARK: - v128

    /// A `v128` value crossing an edge needs two `copyStack`s; only the second
    /// may be folded into the branch, and the first must stay.
    @Test
    func v128EdgeKeepsItsFirstCopy() throws {
        let wat = """
            (module
                (func (export "run") (param $c i32) (result i32)
                    (block (result v128)
                        (v128.const i32x4 1 2 3 4)
                        (v128.const i32x4 5 6 7 8)
                        (br_if 0 (local.get $c))
                        (drop)
                    )
                    (i32x4.extract_lane 0)
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(Self.standaloneCopies(text) >= 1, "both halves of the v128 copy were folded: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i32(1)]) == [.i32(5)])
            #expect(try run([.i32(0)]) == [.i32(1)])
        }
    }
}
