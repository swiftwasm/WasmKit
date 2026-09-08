import Testing
import WAT

@_spi(OnlyForCLI) @testable import WasmKit

/// Tests for collapsing the `br_if` landing pad
/// (`br_if_not cond, +skip ; <copies> ; br target ; skip:`) into a single
/// conditional branch when `copyOnBranch` turned out to emit nothing.
///
/// A `loop (param ...)` / `block (result ...)` target has
/// `frame.copySlotCount != 0`, which used to force the landing-pad shape even
/// when the operands already sat in the destination slots -- two dispatches per
/// guest branch instead of one.
@Suite
struct CollapsedBranchLandingPadTests {

    private static func dump(_ wat: String) throws -> String {
        try FusedCompareBranchTests.dump(wat)
    }

    private static func withInstances(
        _ wat: String, _ body: (Instance) throws -> Void
    ) throws {
        try FusedCompareBranchTests.withInstances(wat, body)
    }

    /// The `counter-param` shape: a `loop (param i32) (result i32)` whose
    /// back-edge needs no copy because the operand is already in the loop's
    /// parameter slot.
    @Test
    func loopWithElidedCopiesCollapsesBackEdge() throws {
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
        #expect(text.contains("br_if reg:"), "back-edge is not a single br_if: \(text)")
        #expect(!text.contains("br_if_not"), "landing pad survived: \(text)")
        // The `br` of the landing pad must be gone; only the trailing
        // `return`s remain as control flow.
        #expect(!text.contains(": br "), "landing pad `br` survived: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            // NOTE: the loop counts *down* to zero, so `run(0)` would wrap all
            // the way around 2^32 before terminating. Only positive inputs.
            #expect(try run([.i32(1)]) == [.i32(0)])
            #expect(try run([.i32(10)]) == [.i32(0)])
            #expect(try run([.i32(1000)]) == [.i32(0)])
        }
    }

    /// The same shape with a fusable comparison as the condition: the collapsed
    /// branch must come out as one fused compare+branch with the
    /// *non*-complemented operator, because it now branches when the condition
    /// is true rather than skipping the landing pad when it is false.
    ///
    /// The loop operand is a plain temporary (not a local or a constant) so
    /// that `preserveOnStack` emits nothing between the comparison and the
    /// branch, which is what keeps the comparison fusable.
    @Test
    func loopWithElidedCopiesCollapsesToFusedBranch() throws {
        let wat = """
            (module
                (func (export "run") (param $n i32) (result i32) (local $i i32)
                    (i32.const 0)
                    (loop $continue (param i32) (result i32)
                        (local.get $i)
                        (i32.add)
                        (local.set $i (i32.add (local.get $i) (i32.const 1)))
                        (i32.lt_s (local.get $i) (local.get $n))
                        (br_if $continue)
                    )
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("br_if.i32.lt_s"), "not fused: \(text)")
        #expect(!text.contains("br_if.i32.ge_s"), "fused with the complement: \(text)")
        #expect(!text.contains("br_if_not"), "landing pad survived: \(text)")
        #expect(!text.contains(": br "), "landing pad `br` survived: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            // sum of 0..<max(n, 1)
            #expect(try run([.i32(0)]) == [.i32(0)])
            #expect(try run([.i32(1)]) == [.i32(0)])
            #expect(try run([.i32(5)]) == [.i32(0 + 1 + 2 + 3 + 4)])
            #expect(try run([.i32(100)]) == [.i32(4950)])
        }
    }

    /// A `br_if` whose target really needs a copy must keep the landing pad:
    /// the copy writes a slot that stays live on the fall-through path, so it
    /// may only run when the branch is taken.
    @Test
    func brIfWithRealCopiesKeepsLandingPad() throws {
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
        #expect(text.contains("br_if_not"), "landing pad was wrongly collapsed: \(text)")
        // The pad's copy is folded into the `br` that ends it (issue 025), so
        // the terminator is a `brCopy` rather than a bare `br`.
        #expect(text.contains("; br "), "landing pad `br` is missing: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            // Taken: the block result is the copied 24.
            #expect(try run([.i32(1)]) == [.i32(24)])
            // Not taken: the copy must not have happened, 42 is still there.
            #expect(try run([.i32(0)]) == [.i32(42)])
        }
    }

    /// Same, with a fusable comparison: the branch stays a `br_if_not`-shaped
    /// fused branch (the complement operator) because the pad is still needed.
    ///
    /// The block operands are temporaries so `preserveOnStack` emits nothing
    /// between the comparison and the branch; the copy that keeps the pad
    /// alive is the one `copyOnBranch` emits *after* it.
    @Test
    func fusedBrIfWithRealCopiesKeepsLandingPad() throws {
        let wat = """
            (module
                (func (export "run") (param $a i32) (param $b i32) (result i32)
                    (block (result i32)
                        (i32.add (local.get $a) (local.get $a))
                        (i32.add (local.get $b) (local.get $b))
                        (i32.lt_s (local.get $a) (local.get $b))
                        (br_if 0)
                        (drop)
                    )
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("br_if.i32.ge_s"), "not fused with the complement: \(text)")
        // See `brIfWithRealCopiesKeepsLandingPad`: the pad ends in a `brCopy`.
        #expect(text.contains("; br "), "landing pad `br` is missing: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            // Taken: the block result is the copied 2*b.
            #expect(try run([.i32(1), .i32(2)]) == [.i32(4)])
            // Not taken: the copy must not have happened, 2*a is still there.
            #expect(try run([.i32(3), .i32(2)]) == [.i32(6)])
        }
    }

    /// `if` with block parameters. `visitIf` has no landing pad of its own (it
    /// branches straight to the `else`/`end` label), so this only pins down
    /// that the shape stays a single conditional branch and stays correct.
    @Test
    func ifWithParamsUsesASingleBranch() throws {
        let wat = """
            (module
                (func (export "run") (param $a i32) (param $c i32) (result i32)
                    (local.get $a)
                    (if (param i32) (result i32) (local.get $c)
                        (then (i32.const 1) (i32.add))
                        (else (i32.const 2) (i32.add)))
                )
            )
            """
        let text = try Self.dump(wat)
        // Exactly one conditional branch for the `if` itself.
        let conditionalBranches = text.split(separator: "\n").filter { $0.contains("br_if") }.count
        #expect(conditionalBranches == 1, "unexpected branch shape: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i32(10), .i32(1)]) == [.i32(11)])
            #expect(try run([.i32(10), .i32(0)]) == [.i32(12)])
        }
    }

    /// A `br_if` that leaves a `try_table` must keep the landing pad so that
    /// `catchHandlersEnd` runs on the taken path only.
    @Test
    func brIfLeavingTryTableKeepsCatchHandlersEnd() throws {
        let wat = """
            (module
                (tag $e)
                (func (export "run") (param $c i32) (result i32)
                    (block $out (result i32)
                        (block $h
                            (try_table (catch_all $h)
                                (local.get $c)
                                (br_if $out (local.get $c))
                                (i32.const 7)
                                (br $out)
                            )
                            (i32.const 8)
                            (br $out)
                        )
                        (i32.const 9)
                    )
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("br_if_not"), "the try_table landing pad was collapsed: \(text)")
        #expect(text.contains("catchHandlersEnd"), "catchHandlersEnd is missing: \(text)")
        // The pad must be `br_if_not ; catchHandlersEnd ; br`.
        let lines = text.split(separator: "\n").map(String.init)
        let padStart = try #require(lines.firstIndex(where: { $0.contains("br_if_not") }))
        #expect(lines[padStart + 1].contains("catchHandlersEnd"), "unexpected pad: \(text)")
        #expect(lines[padStart + 2].contains(": br "), "unexpected pad: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i32(0)]) == [.i32(7)])
            #expect(try run([.i32(5)]) == [.i32(5)])
        }
    }

    /// A `br_if` that throws inside the `try_table` it leaves: exercises that
    /// the handler stack is still balanced after the landing-pad branch runs.
    @Test
    func tryTableStillCatchesAfterBrIf() throws {
        let wat = """
            (module
                (tag $e)
                (func $thrower (throw $e))
                (func (export "run") (param $c i32) (result i32)
                    (block $out (result i32)
                        (block $h
                            (try_table (catch_all $h)
                                (local.get $c)
                                (br_if $out (local.get $c))
                                (call $thrower)
                                (i32.const 7)
                                (br $out)
                            )
                            (i32.const 8)
                            (br $out)
                        )
                        (i32.const 9)
                    )
                )
            )
            """
        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            // Not taken: falls into the throw, caught by `catch_all`.
            #expect(try run([.i32(0)]) == [.i32(9)])
            // Taken: leaves the try_table with the handler popped.
            #expect(try run([.i32(3)]) == [.i32(3)])
        }
    }
}
