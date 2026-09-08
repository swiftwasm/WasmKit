import Testing
import WAT

@_spi(OnlyForCLI) @testable import WasmKit

/// Tests for issues 028 (`br_table`), 029 (`select`) and 034 (`copyStack2`).
///
/// All three reshape instructions the spec suite already covers, so these tests
/// pin the *translator's* choices -- the clamp's edge indices, which `select`
/// form is emitted for which condition source, and when two adjacent copies may
/// and may not be folded -- and run each module under both threading models.
@Suite
struct BrTableSelectCopyPairTests {

    private static func dump(_ wat: String) throws -> String {
        try FusedCompareBranchTests.dump(wat)
    }

    private static func withInstances(
        _ wat: String, _ body: (Instance) throws -> Void
    ) throws {
        try FusedCompareBranchTests.withInstances(wat, body)
    }

    /// The dump of one function by index, so an assertion about "no copies
    /// here" is not confused by another function's return-value copy. The dump
    /// carries no names in these tests, only `==== Function[N] ====`.
    private static func body(_ text: String, _ index: Int) -> String {
        let chunks = text.components(separatedBy: "==== Function")
        guard index + 1 < chunks.count else { return text }
        return chunks[index + 1]
    }

    // MARK: - Issue 028: `br_table`

    /// The clamp is `min(index, count - 1)`, with the index read as an unsigned
    /// 32-bit value: every index at or past the last entry takes the default
    /// target, and so does a "negative" one (which is a huge unsigned index).
    ///
    /// The immediate stores `count - 1` rather than `count`, so an off-by-one
    /// there shows up as the wrong arm being taken at exactly these indices.
    @Test
    func brTableEdgeIndices() throws {
        let wat = """
            (module
                (func (export "run") (param $i i32) (result i32)
                    (block $d
                        (block $c
                            (block $b
                                (block $a
                                    (br_table $a $b $c $d (local.get $i))
                                )
                                (return (i32.const 10))
                            )
                            (return (i32.const 20))
                        )
                        (return (i32.const 30))
                    )
                    (i32.const 40)
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("br_table"), "no br_table emitted: \(text)")
        #expect(text.contains("4 cases"), "table lost an entry: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i32(0)]) == [.i32(10)])  // first entry
            #expect(try run([.i32(1)]) == [.i32(20)])
            #expect(try run([.i32(2)]) == [.i32(30)])  // count - 1, the last real entry
            #expect(try run([.i32(3)]) == [.i32(40)])  // count, i.e. the default
            #expect(try run([.i32(4)]) == [.i32(40)])
            #expect(try run([.i32(0x7FFF_FFFF)]) == [.i32(40)])
            // Read unsigned: -1 is 4294967295, not "before the table".
            #expect(try run([.i32(UInt32(bitPattern: -1))]) == [.i32(40)])
            #expect(try run([.i32(UInt32(bitPattern: Int32.min))]) == [.i32(40)])
        }
    }

    /// A one-entry `br_table` is the degenerate case of the clamp
    /// (`lastIndex == 0`): every index takes the only target.
    @Test
    func brTableWithASingleEntry() throws {
        let wat = """
            (module
                (func (export "run") (param $i i32) (result i32)
                    (block $only
                        (br_table $only (local.get $i))
                    )
                    (i32.const 7)
                )
            )
            """
        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            for index in [Int32(0), 1, 2, 1000, -1, Int32.max, Int32.min] {
                #expect(try run([.i32(UInt32(bitPattern: index))]) == [.i32(7)])
            }
        }
    }

    /// The table's entries point at landing pads that copy the block result,
    /// so each arm has to keep both its copy and its own branch target.
    @Test
    func brTableArmsWithDifferentStackHeights() throws {
        let wat = """
            (module
                (func (export "run") (param $i i32) (param $x i32) (result i32)
                    (block $a (result i32)
                        (block $b (result i32)
                            (local.get $x)
                            (br_table $a $b $a (local.get $i))
                        )
                        (i32.const 100)
                        (i32.add)
                    )
                )
            )
            """
        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            // index 0 -> $a directly, carrying `x`
            #expect(try run([.i32(0), .i32(5)]) == [.i32(5)])
            // index 1 -> $b, whose continuation adds 100
            #expect(try run([.i32(1), .i32(5)]) == [.i32(105)])
            // index 2 and beyond -> the default, $a again
            #expect(try run([.i32(2), .i32(5)]) == [.i32(5)])
            #expect(try run([.i32(99), .i32(5)]) == [.i32(5)])
        }
    }

    // MARK: - Issue 029: `select`

    /// A `local.set` of a `select` result relinks the `select` instead of
    /// copying: the dump must show the `select` writing the local directly and
    /// contain no copy of its result.
    @Test
    func selectResultIsRelinkedIntoTheLocal() throws {
        let wat = """
            (module
                (global $g (mut i32) (i32.const 0))
                (func (export "run") (param $c i32) (local $r i32)
                    (local.set $r
                        (select (i32.const 11) (i32.const 22) (local.get $c)))
                    (global.set $g (local.get $r))
                )
                (func (export "get") (result i32) (global.get $g))
            )
            """
        let text = try Self.dump(wat)
        let run = Self.body(text, 0)
        #expect(run.contains("= select "), "no select emitted: \(text)")
        #expect(!run.contains("= copy "), "select result was copied: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            let get = try #require(instance.exports[function: "get"])
            _ = try run([.i32(1)])
            #expect(try get([]) == [.i32(11)])
            _ = try run([.i32(0)])
            #expect(try get([]) == [.i32(22)])
            // Any non-zero condition selects the first operand.
            _ = try run([.i32(UInt32(bitPattern: -1))])
            #expect(try get([]) == [.i32(11)])
            _ = try run([.i32(0x1_0000)])
            #expect(try get([]) == [.i32(11)])
        }
    }

    /// The condition comes from an arithmetic instruction that has an
    /// accumulator form, so the pair collapses to `<op>ToAcc` + `select acc`.
    @Test
    func selectWithAnArithmeticConditionUsesTheAccumulator() throws {
        let wat = """
            (module
                (func (export "run") (param $a i32) (param $b i32) (result i32)
                    (select (i32.const 11) (i32.const 22)
                        (i32.and (local.get $a) (local.get $b)))
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("= select acc ?"), "condition did not travel in ireg: \(text)")
        #expect(text.contains("acc = i32.and"), "producer was not rewound: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i32(3), .i32(1)]) == [.i32(11)])
            #expect(try run([.i32(2), .i32(1)]) == [.i32(22)])
            // Only the low 32 bits of `ireg` are tested, which is all an `i32`
            // condition has.
            #expect(try run([.i32(UInt32(bitPattern: -1)), .i32(0x8000_0000)]) == [.i32(11)])
        }
    }

    /// The condition comes from a *comparison*, which has no accumulator form.
    ///
    /// Issue 029 left this case on the slot form and recorded it as its open
    /// follow-up; issue 049 closed it with the `select{I32,I64}<cmp>` family, so
    /// what this now pins is that the comparison is folded into the `select`
    /// **and** that the result is still relinked into the local (the relink is
    /// what issue 029 added, and it has to survive the new opcode).
    @Test
    func selectWithAComparisonConditionIsFused() throws {
        let wat = """
            (module
                (global $g (mut i32) (i32.const 0))
                (func (export "run") (param $a i32) (param $b i32) (local $r i32)
                    (local.set $r
                        (select (i32.const 11) (i32.const 22)
                            (i32.gt_s (local.get $a) (local.get $b))))
                    (global.set $g (local.get $r))
                )
                (func (export "get") (result i32) (global.get $g))
            )
            """
        let text = try Self.dump(wat)
        let run = Self.body(text, 0)
        #expect(run.contains("= select.i32.lt_s "), "the comparison was not fused: \(text)")
        #expect(!run.contains("= i32.gt_s "), "the comparison survived: \(text)")
        #expect(!run.contains("= copy "), "select result was copied: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            let get = try #require(instance.exports[function: "get"])
            _ = try run([.i32(5), .i32(1)])
            #expect(try get([]) == [.i32(11)])
            _ = try run([.i32(1), .i32(5)])
            #expect(try get([]) == [.i32(22)])
            _ = try run([.i32(1), .i32(1)])
            #expect(try get([]) == [.i32(22)])
        }
    }

    /// The condition is a plain `local.get`, i.e. no instruction produced it:
    /// nothing to fold, nothing to relink onto.
    @Test
    func selectWithALocalCondition() throws {
        let wat = """
            (module
                (func (export "run") (param $c i32) (param $x i64) (param $y i64) (result i64)
                    (select (local.get $x) (local.get $y) (local.get $c))
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("= select reg:"), "expected the slot form: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i32(1), .i64(7), .i64(9)]) == [.i64(7)])
            #expect(try run([.i32(0), .i64(7), .i64(9)]) == [.i64(9)])
        }
    }

    /// A condition loaded from memory: the load has an accumulator form too, so
    /// this is the second way into `selectAcc`.
    @Test
    func selectWithALoadedCondition() throws {
        let wat = """
            (module
                (memory 1)
                (func (export "run") (param $p i32) (result i32)
                    (select (i32.const 11) (i32.const 22)
                        (i32.load (local.get $p)))
                )
                (func (export "store") (param $p i32) (param $v i32)
                    (i32.store (local.get $p) (local.get $v))
                )
            )
            """
        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            let store = try #require(instance.exports[function: "store"])
            _ = try store([.i32(0), .i32(0)])
            _ = try store([.i32(4), .i32(1)])
            #expect(try run([.i32(0)]) == [.i32(22)])
            #expect(try run([.i32(4)]) == [.i32(11)])
        }
    }

    /// `select` on a `v128` is two instructions writing two slots, so it must
    /// keep the plain form and must not be relinked.
    @Test
    func v128SelectIsNotRelinked() throws {
        let wat = """
            (module
                (func (export "run") (param $c i32) (result i64) (local $r v128)
                    (local.set $r
                        (select
                            (v128.const i64x2 1 2)
                            (v128.const i64x2 3 4)
                            (local.get $c)))
                    (i64x2.extract_lane 1 (local.get $r))
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(!text.contains("= select acc"), "a v128 select must not use ireg: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i32(1)]) == [.i64(2)])
            #expect(try run([.i32(0)]) == [.i64(4)])
        }
    }

    /// `select` evaluates both operands, including when one of them is the
    /// result the `select` itself writes back into a local.
    @Test
    func selectWhoseResultAliasesAnOperand() throws {
        let wat = """
            (module
                (func (export "run") (param $c i32) (param $x i32) (result i32) (local $r i32)
                    (local.set $r (i32.const 5))
                    (local.set $r
                        (select (local.get $r) (local.get $x) (local.get $c)))
                    (local.get $r)
                )
            )
            """
        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i32(1), .i32(99)]) == [.i32(5)])
            #expect(try run([.i32(0), .i32(99)]) == [.i32(99)])
        }
    }

    // MARK: - Issue 034: `copyStack2`

    /// Two independent copies on a `loop`'s entry edge become one
    /// `copyStack2`.
    ///
    /// The edge is chosen deliberately: a pair immediately followed by a
    /// *branch* is split apart again, because the branch can perform the second
    /// copy for free (see ``ISeqBuilder/takeFusableCopy()``). A loop header
    /// pins a label instead, so nothing follows the pair that could absorb it.
    @Test
    func twoAdjacentCopiesBecomeOneInstruction() throws {
        let wat = """
            (module
                (func (export "run") (param $a i32) (param $b i32) (result i32)
                    (local.get $a)
                    (local.get $b)
                    (loop $l (param i32 i32) (result i32)
                        (i32.sub)
                    )
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("= copy2 "), "the pair was not folded: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i32(9), .i32(4)]) == [.i32(5)])
        }
    }

    /// A pair immediately before a branch is split back apart, so the branch
    /// absorbs the second copy: `copyStack ; brCopy`, one instruction less than
    /// `copyStack2 ; br`.
    @Test
    func aPairInFrontOfABranchIsSplitSoTheBranchAbsorbsIt() throws {
        let wat = """
            (module
                (func (export "run") (param $a i32) (param $b i32) (result i32)
                    (block $out (result i32 i32)
                        (local.get $a)
                        (local.get $b)
                        (br $out)
                    )
                    (i32.sub)
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(!text.contains("= copy2 "), "the pair should have been split: \(text)")
        #expect(text.contains(" ; br "), "the branch did not absorb a copy: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i32(9), .i32(4)]) == [.i32(5)])
        }
    }

    /// A `v128` value on a branch edge is copied one slot at a time, and the
    /// two slots overlap when the destination is one slot above the source:
    /// the second copy would then read what the first wrote. The peephole must
    /// refuse, leaving two ordered `copyStack`s.
    ///
    /// The result is what pins the semantics: folding it would make the high
    /// half a duplicate of the low one.
    @Test
    func overlappingSlotCopiesAreNotFolded() throws {
        let wat = """
            (module
                (func (export "run") (result i64)
                    (local $v v128)
                    (local.set $v (v128.const i64x2 0x1111 0x2222))
                    (block $out (result v128)
                        (local.get $v)
                        (br $out)
                    )
                    (i64x2.extract_lane 1)
                )
            )
            """
        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([]) == [.i64(0x2222)])
        }
    }

    /// A parallel move whose two halves really do overlap: the block takes two
    /// parameters and the back edge swaps them. Whatever the translator folds,
    /// the values must come out swapped on every iteration.
    @Test
    func swappedLoopParametersKeepTheirOrder() throws {
        let wat = """
            (module
                (func (export "run") (param $n i32) (result i32 i32)
                    (local $a i32) (local $b i32)
                    (i32.const 1)
                    (i32.const 2)
                    (local.get $n)
                    (loop $l (param i32 i32 i32) (result i32 i32 i32)
                        (local.set $n)
                        (local.set $b)
                        (local.set $a)
                        (local.get $b)
                        (local.get $a)
                        (local.get $n)
                        (i32.const 1)
                        (i32.sub)
                        (local.tee $n)
                        (local.get $n)
                        (br_if $l)
                    )
                    (drop)
                )
            )
            """
        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            // One trip swaps once, two trips swap back.
            #expect(try run([.i32(1)]) == [.i32(2), .i32(1)])
            #expect(try run([.i32(2)]) == [.i32(1), .i32(2)])
            #expect(try run([.i32(3)]) == [.i32(2), .i32(1)])
        }
    }

    /// Three adjacent copies lower to `copyStack2` followed by a plain
    /// `copyStack` -- the fused instruction is not itself a folding candidate.
    @Test
    func threeAdjacentCopiesFoldOnlyTheFirstTwo() throws {
        let wat = """
            (module
                (func (export "run") (param $a i32) (param $b i32) (param $c i32) (result i32)
                    (block $out (result i32 i32 i32)
                        (local.get $a)
                        (local.get $b)
                        (local.get $c)
                        (br $out)
                    )
                    (i32.add)
                    (i32.add)
                )
            )
            """
        let text = try Self.dump(wat)
        let pairs = text.split(separator: "\n").count { $0.contains("= copy2 ") }
        #expect(pairs == 1, "expected exactly one copy2: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i32(1), .i32(2), .i32(4)]) == [.i32(7)])
        }
    }

    /// A label pinned between two copies means control can reach the second
    /// without having run the first, so they must not be folded.
    @Test
    func aLabelBetweenTwoCopiesBlocksTheFold() throws {
        let wat = """
            (module
                (func (export "run") (param $n i32) (param $x i32) (result i32)
                    (local.get $x)
                    (local.get $n)
                    (loop $l (param i32 i32) (result i32)
                        (local.set $n)
                        (local.set $x)
                        (local.get $x)
                        (local.get $n)
                        (i32.const 1)
                        (i32.sub)
                        (local.tee $n)
                        (local.get $n)
                        (br_if $l)
                        (drop)
                    )
                )
            )
            """
        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i32(3), .i32(42)]) == [.i32(42)])
            #expect(try run([.i32(1), .i32(42)]) == [.i32(42)])
        }
    }

    /// The pair still runs before the branch it precedes, and the branch is
    /// still taken on the right condition.
    @Test
    func aPairInFrontOfAConditionalBranch() throws {
        let wat = """
            (module
                (func (export "run") (param $c i32) (param $a i32) (param $b i32) (result i32)
                    (block $out (result i32 i32)
                        (local.get $a)
                        (local.get $b)
                        (br_if $out (local.get $c))
                        (drop)
                        (drop)
                        (i32.const 100)
                        (i32.const 1)
                    )
                    (i32.sub)
                )
            )
            """
        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i32(1), .i32(9), .i32(4)]) == [.i32(5)])
            #expect(try run([.i32(0), .i32(9), .i32(4)]) == [.i32(99)])
        }
    }
}
