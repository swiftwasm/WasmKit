import Testing
import WAT

@_spi(OnlyForCLI) @testable import WasmKit

/// Tests for issue 008: `local.tee` / `v128` result relinking, the
/// inverse-copy peephole and `i64.eqz` branch fusion.
@Suite
struct LocalTeeRelinkingTests {

    private static func dump(_ wat: String) throws -> String {
        try FusedCompareBranchTests.dump(wat)
    }

    private static func withInstances(
        _ wat: String, _ body: (Instance) throws -> Void
    ) throws {
        try FusedCompareBranchTests.withInstances(wat, body)
    }

    /// Number of `copyStack` instructions in a dump.
    private static func copyCount(_ text: String) -> Int {
        text.split(separator: "\n").filter { $0.contains("= copy reg:") }.count
    }

    // MARK: - `local.tee` relinking

    /// The producer of a `local.tee`'d value writes the local's slot directly;
    /// no `copyStack` is left behind.
    @Test
    func teeRelinksProducerIntoTheLocal() throws {
        let wat = """
            (module
                (func (export "run") (param $a i32) (param $b i32) (result i32)
                    (local $t i32)
                    (local.tee $t (i32.add (local.get $a) (local.get $b)))
                    (local.get $t)
                    (i32.add)
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(Self.copyCount(text) == 1, "expected only the result copy, got: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i32(3), .i32(4)]) == [.i32(14)])
            #expect(try run([.i32(0), .i32(0)]) == [.i32(0)])
            #expect(try run([.i32(UInt32(bitPattern: -1)), .i32(1)]) == [.i32(0)])
        }
    }

    /// The tee'd value stays on the stack as an alias of the local. Writing the
    /// same local again before it is consumed must materialize the old value
    /// first (`preserveLocalsOnStack`), exactly as it does for `local.get`.
    ///
    /// `(local.tee $t X) (local.set $t Y) (local.get $t) (i32.sub)` leaves
    /// `X - Y` on the stack: the first operand is the tee'd value (X), the
    /// second is what the local holds afterwards (Y).
    @Test
    func teeThenOverwriteLocalThenUseTeedValue() throws {
        let wat = """
            (module
                (func (export "run") (param $x i32) (param $y i32) (result i32)
                    (local $t i32)
                    (local.tee $t (i32.mul (local.get $x) (i32.const 1)))
                    (local.set $t (i32.mul (local.get $y) (i32.const 1)))
                    (local.get $t)
                    (i32.sub)
                )
            )
            """
        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i32(10), .i32(3)]) == [.i32(7)])
            #expect(try run([.i32(0), .i32(5)]) == [.i32(UInt32(bitPattern: -5))])
            #expect(try run([.i32(UInt32(bitPattern: -7)), .i32(UInt32(bitPattern: -2))]) == [.i32(UInt32(bitPattern: -5))])
        }
    }

    /// A relinked tee inside a loop: the producer is inside the body, so it is
    /// re-executed on every iteration and relinking is sound. The loop also
    /// checks that the relink is not applied across the loop header (which
    /// would hoist the write of the local out of the body).
    @Test
    func teeInsideALoop() throws {
        let wat = """
            (module
                (func (export "run") (param $n i32) (result i32)
                    (local $acc i32)
                    (loop $continue
                        (local.set $acc (i32.add (local.get $acc) (local.get $n)))
                        (local.tee $n (i32.sub (local.get $n) (i32.const 1)))
                        (br_if $continue)
                    )
                    (local.get $acc)
                )
            )
            """
        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            // sum(1...n)
            #expect(try run([.i32(1)]) == [.i32(1)])
            #expect(try run([.i32(4)]) == [.i32(10)])
            #expect(try run([.i32(10)]) == [.i32(55)])
        }
    }

    /// `counter-param` from the wasmi benchmark suite: the loop body must be
    /// exactly `i32.sub ; copy ; br_if` -- one copy, not two.
    @Test
    func counterParamLoopHasOneCopyPerIteration() throws {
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
        // Three `copy` lines remain in the whole function: the loop-parameter
        // materialization on entry, the `slotToAcc` that seeds the loop-carried
        // accumulator (issue 012 stage 1b, printed as `acc = copy`), and the
        // one inside the body. The `local.tee` copy and the result copy of the
        // old lowering are gone.
        #expect(Self.copyCount(text) == 4, "unexpected copy count: \(text)")
        // The subtraction reads its left operand out of the accumulator and
        // leaves the result there as well as in the local's slot, so the
        // loop-carried dependency never goes through memory.
        #expect(text.contains("acc = copy reg:"), "no accumulator seed: \(text)")
        // This dump is token-threaded, where the immediate-operand forms are not
        // emitted (see `ImmediateOperandTests.tokenThreadingKeepsTheRegisterRegisterForms`),
        // so the `1` still comes from a slot.
        #expect(text.contains("= acc = i32.sub acc,"), "sub disappeared: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i32(1)]) == [.i32(0)])
            #expect(try run([.i32(1000)]) == [.i32(0)])
        }
    }

    /// A `v128` result occupies two slots; relinking redirects the single base
    /// register the producer writes both of them from.
    @Test
    func teeOfV128Relinks() throws {
        let wat = """
            (module
                (func (export "run") (param $x i64) (result i64)
                    (local $v v128)
                    (local.tee $v (i64x2.splat (local.get $x)))
                    (i64x2.extract_lane 1)
                    (i64.add (i64x2.extract_lane 0 (local.get $v)))
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(Self.copyCount(text) == 1, "expected only the result copy, got: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i64(21)]) == [.i64(42)])
            #expect(try run([.i64(0)]) == [.i64(0)])
            #expect(try run([.i64(UInt64(bitPattern: -3))]) == [.i64(UInt64(bitPattern: -6))])
        }
    }

    /// `local.set` of a `v128` relinks too, and the two slots of the local must
    /// both end up written.
    @Test
    func setOfV128Relinks() throws {
        let wat = """
            (module
                (func (export "run") (param $lo i64) (param $hi i64) (result i64)
                    (local $v v128)
                    (local.set $v (i64x2.replace_lane 1 (i64x2.splat (local.get $lo)) (local.get $hi)))
                    (i64.sub
                        (i64x2.extract_lane 1 (local.get $v))
                        (i64x2.extract_lane 0 (local.get $v)))
                )
            )
            """
        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i64(10), .i64(31)]) == [.i64(21)])
            #expect(try run([.i64(UInt64(bitPattern: -5)), .i64(UInt64(bitPattern: -5))]) == [.i64(0)])
        }
    }

    /// A `v128` producer whose input is the very local it is relinked into
    /// (`v = v + v`): the handler must read both operand slots before writing
    /// the result, which is what makes the aliasing safe.
    @Test
    func v128RelinkAliasingItsOwnInput() throws {
        let wat = """
            (module
                (func (export "run") (param $x i64) (result i64)
                    (local $v v128)
                    (local.set $v (i64x2.splat (local.get $x)))
                    (local.set $v (i64x2.add (local.get $v) (local.get $v)))
                    (i64x2.extract_lane 0 (local.get $v))
                )
            )
            """
        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i64(3)]) == [.i64(6)])
            #expect(try run([.i64(UInt64(bitPattern: -4))]) == [.i64(UInt64(bitPattern: -8))])
        }
    }

    /// Relinking must not fire when the value being set was not produced by the
    /// last emitted instruction. Here the value comes from another local, so a
    /// real copy has to be emitted.
    @Test
    func setFromAnotherLocalStillCopies() throws {
        let wat = """
            (module
                (func (export "run") (param $a i32) (result i32)
                    (local $t i32)
                    (local.set $t (local.get $a))
                    (local.get $t)
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("= copy reg:"), "the copy was wrongly elided: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i32(9)]) == [.i32(9)])
        }
    }

    // MARK: - Inverse-copy peephole

    /// `copy B <- A` followed by `copy A <- B` is one copy: the second writes
    /// back what the first just read.
    ///
    /// The shape is produced by a `local.tee` whose relink is refused (the
    /// value comes from another local, so the tee emits a real copy into the
    /// local) followed by a branch that has to materialize the tee'd value back
    /// into its stack slot.
    @Test
    func inverseCopyPairIsCollapsed() throws {
        let wat = """
            (module
                (func (export "run") (param $n i32) (param $m i32) (result i32)
                    (local.get $n)
                    (loop $continue (param i32) (result i32)
                        (drop)
                        (local.tee $n (i32.sub (local.get $n) (i32.const 1)))
                        (local.get $n)
                        (br_if $continue)
                    )
                )
            )
            """
        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i32(1), .i32(0)]) == [.i32(0)])
            #expect(try run([.i32(50), .i32(0)]) == [.i32(0)])
        }
    }

    /// The peephole must not fire when a label sits between the two copies:
    /// control can then reach the second copy without having run the first.
    ///
    /// `(block ... (br_if 0) ...)`: the branch's landing pad copies into the
    /// block's result slot, and the block's `end` pins the continuation label
    /// right after it. Whatever copy follows the label is reachable from the
    /// branch and must survive.
    @Test
    func labelBetweenCopiesBlocksThePeephole() throws {
        let wat = """
            (module
                (func (export "run") (param $c i32) (param $x i32) (result i32)
                    (local $t i32)
                    (local.set $t
                        (block (result i32)
                            (local.get $x)
                            (i32.const 7)
                            (local.get $c)
                            (br_if 0)
                            (drop)
                            (drop)
                            (i32.const 99)
                        )
                    )
                    (local.get $t)
                )
            )
            """
        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            // Branch taken: the block's result is the 7 copied by the pad.
            #expect(try run([.i32(1), .i32(5)]) == [.i32(7)])
            // Not taken: the 7 is dropped and 99 is the result.
            #expect(try run([.i32(0), .i32(5)]) == [.i32(99)])
        }
    }

    /// A copy into a slot the loop back-edge re-enters must not be folded away
    /// against a copy from before the loop header.
    ///
    /// The lowering is exactly the pair the peephole looks for, with the loop
    /// label pinned between them:
    ///
    ///     0x00: reg:5  = copy reg:-4     ; loop-parameter materialization
    ///     0x02: reg:-4 = copy reg:5      ; <- loop header is pinned here
    ///
    /// Deleting the second copy would leave `$n` holding its entry value
    /// forever, so the loop would not terminate.
    ///
    /// (The peephole's other guard -- "nothing emitted since", which stops a
    /// copy before a `brIfNot`/`br` from being paired with one after it -- has
    /// no known reachable shape: a pre-branch copy always reads a local or a
    /// constant slot, and a landing pad never writes one. It is kept so the
    /// soundness argument stays local to `emitCopyStack`.)
    @Test
    func loopHeaderBlocksThePeephole() throws {
        let wat = """
            (module
                (func (export "run") (param $n i32) (result i32)
                    (local $acc i32)
                    (local.get $n)
                    (loop $continue (param i32) (result i32)
                        (local.set $n)
                        (local.set $acc (i32.add (local.get $acc) (local.get $n)))
                        (local.tee $n (i32.sub (local.get $n) (i32.const 1)))
                        (local.get $n)
                        (br_if $continue)
                    )
                    (drop)
                    (local.get $acc)
                )
            )
            """
        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i32(1)]) == [.i32(1)])
            #expect(try run([.i32(4)]) == [.i32(10)])
            #expect(try run([.i32(10)]) == [.i32(55)])
        }
    }

    // MARK: - `i64.eqz` fusion

    /// `i64.eqz` + `br_if` folds into `brIfI64Eqz`, and `i64.eqz` + `if`
    /// (which lowers to `br_if_not`) into `brIfI64Nez`.
    @Test
    func i64EqzFusesIntoTheBranch() throws {
        let wat = """
            (module
                (func (export "brif") (param $a i64) (result i32)
                    (block
                        (br_if 0 (i64.eqz (local.get $a)))
                        (return (i32.const 0))
                    )
                    (i32.const 1)
                )
                (func (export "iff") (param $a i64) (result i32)
                    (if (i64.eqz (local.get $a))
                        (then (return (i32.const 1)))
                    )
                    (i32.const 0)
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("br_if.i64.eqz"), "br_if was not fused: \(text)")
        #expect(text.contains("br_if.i64.nez"), "if was not fused: \(text)")
        #expect(!text.contains("= i64.eqz "), "the standalone i64.eqz survived: \(text)")

        try Self.withInstances(wat) { instance in
            let brif = try #require(instance.exports[function: "brif"])
            let iff = try #require(instance.exports[function: "iff"])
            // The interesting values are the ones with a zero low 32 bits but
            // a non-zero high half: a 32-bit test would call them zero.
            let nonZero: [UInt64] = [
                1, UInt64(bitPattern: -1), 42, 0x1_0000_0000,
                UInt64(bitPattern: -0x1_0000_0000), 0x7FFF_FFFF_0000_0000,
                UInt64(bitPattern: Int64.min), UInt64(bitPattern: Int64.max),
                0x1234_5678_0000_0000,
            ]
            #expect(try brif([.i64(0)]) == [.i32(1)])
            #expect(try iff([.i64(0)]) == [.i32(1)])
            for value in nonZero {
                #expect(try brif([.i64(value)]) == [.i32(0)], "brif(\(value))")
                #expect(try iff([.i64(value)]) == [.i32(0)], "iff(\(value))")
            }
        }
    }

    /// `i64.eqz` whose result is stored in a local instead of consumed by a
    /// branch keeps the standalone opcode and still computes a 64-bit test.
    @Test
    func i64EqzStoredInALocalIsNotFused() throws {
        let wat = """
            (module
                (func (export "run") (param $a i64) (result i32)
                    (local $t i32)
                    (local.set $t (i64.eqz (local.get $a)))
                    (local.get $t)
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("= i64.eqz "), "the i64.eqz was wrongly removed: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i64(0)]) == [.i32(1)])
            #expect(try run([.i64(0x1_0000_0000)]) == [.i32(0)])
            #expect(try run([.i64(1)]) == [.i32(0)])
        }
    }

    /// A back-edge fused from `i64.eqz` (negative offset) whose loop variable
    /// passes through a value with a zero low 32 bits: `0x1_0000_0000`. A
    /// 32-bit test would stop the loop there.
    @Test
    func fusedI64EqzBackEdgeCrossesAZeroLowHalf() throws {
        let wat = """
            (module
                (func (export "run") (param $n i64) (result i64)
                    (local $i i64)
                    (local $count i64)
                    (local.set $i (local.get $n))
                    (block $break
                        (loop $continue
                            (local.set $count (i64.add (local.get $count) (i64.const 1)))
                            (local.set $i (i64.sub (local.get $i) (i64.const 0x100000000)))
                            (br_if $break (i64.eqz (local.get $i)))
                            (br $continue)
                        )
                    )
                    (local.get $count)
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("br_if.i64.eqz"), "not fused: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            // Every intermediate value has a zero low 32 bits; only the last
            // one is actually zero.
            #expect(try run([.i64(0x1_0000_0000)]) == [.i64(1)])
            #expect(try run([.i64(0x3_0000_0000)]) == [.i64(3)])
            #expect(try run([.i64(0xA_0000_0000)]) == [.i64(10)])
        }
    }
}
