import Testing
import WAT

@_spi(OnlyForCLI) @testable import WasmKit

/// Tests for the loop-carried accumulator (issue 012 stage 1b).
///
/// A `loop` whose last block parameter is a scalar integer may carry that
/// parameter round its back edge in `ireg` instead of reloading it from a frame
/// slot every iteration. `visitLoop` seeds the register from the parameter's
/// slot on the entry edge; the *first* instruction of the body reads it from
/// there and leaves its own result both in the slot and in `ireg`
/// (`<t><op>FromAccToAcc`), so the loop-carried dependency never goes through
/// memory.
///
/// The decision has to be taken before the body has been seen, so it is a
/// guess. Every back edge that cannot hand the value on in `ireg` -- a body
/// that called out, a label pinned in between, a `br_table` (whose handler
/// contains a real call and therefore hands on an indeterminate accumulator),
/// an exception-handler unwind -- **undoes** the fold by patching the header
/// instruction back to its slot form. That is what the "must not carry" tests
/// below check, and it is sound because the parameter's slot is written on
/// every edge exactly as it was before: nothing about the branch copies
/// changed.
@Suite
struct AccumulatorLoopTests {

    /// Whether the dump contains the stage-1b loop-carried chaining form,
    /// `<slot> = acc = <op> acc, <slot>`.
    ///
    /// Matched on the whole line rather than on `"= acc = "` alone: issue 031's
    /// `<slot> = acc = <op> <slot>, <slot>` prints the same prefix but is a
    /// different opcode family that says nothing about the loop parameter, and
    /// an ordinary accumulator consumer elsewhere in the function supplies the
    /// `"acc, "` on its own.
    static func carriesTheLoopParameter(_ text: String) -> Bool {
        text.split(separator: "\n").contains { line in
            guard let rhs = line.range(of: "= acc = ") else { return false }
            return line[rhs.upperBound...].contains("acc, ")
        }
    }

    static func dump(_ wat: String) throws -> String {
        try FusedCompareBranchTests.dump(wat)
    }
    static func withInstances(_ wat: String, _ body: (Instance) throws -> Void) throws {
        try FusedCompareBranchTests.withInstances(wat, body)
    }

    /// The wasmi-benchmarks `counter-param` loop, which is what this stage
    /// exists for: two VM operations and, now, no store-to-load hop on the
    /// loop-carried value at all.
    @Test
    func counterParamCarriesItsParameterInTheAccumulator() throws {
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
        #expect(text.contains("acc = copy reg:"), "the entry edge did not seed the accumulator\n\(text)")
        #expect(
            text.contains("= acc = i32.sub acc,"),
            "the loop header did not read and keep the accumulator\n\(text)")
        // The back edge is a single fused copy-and-branch: the value is already
        // in `ireg`, so no refill and no landing pad.
        #expect(!text.contains("br_if_not"), "the landing pad survived\n\(text)")
        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i32(1)]) == [.i32(0)])
            #expect(try run([.i32(2)]) == [.i32(0)])
            #expect(try run([.i32(1000)]) == [.i32(0)])
        }
    }

    /// A loop that accumulates rather than counting down, so the parameter's
    /// value is checked and not just the loop's termination.
    ///
    /// The condition is a parameter the body never writes, so the branch needs
    /// no instruction of its own and the header's result reaches the back edge
    /// still in `ireg`.
    @Test
    func aLoopCarriedSumIsCorrect() throws {
        let wat = """
            (module
                (func (export "run") (param $acc i32) (param $k i32) (param $c i32) (result i32)
                    (local.get $acc)
                    (loop $continue (param i32) (result i32)
                        (i32.add (local.get $k))
                        (local.tee $acc)
                        (br_if $continue (local.get $c))
                    )
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("= acc = i32.add acc,"), "no loop-carried accumulator\n\(text)")
        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            // `c` is zero, so the body runs exactly once.
            #expect(try run([.i32(7), .i32(5), .i32(0)]) == [.i32(12)])
            #expect(try run([.i32(0xffff_ffff), .i32(1), .i32(0)]) == [.i32(0)])
        }
    }

    /// `i64` as well as `i32`: the accumulator holds the slot representation of
    /// either, and an `i64` chain reads and writes the whole register.
    @Test
    func a64BitLoopParameterIsCarried() throws {
        let wat = """
            (module
                (func (export "run") (param $n i64) (param $k i64) (param $c i32) (result i64)
                    (local.get $n)
                    (loop $continue (param i64) (result i64)
                        (i64.sub (local.get $k))
                        (local.tee $n)
                        (br_if $continue (local.get $c))
                    )
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("= acc = i64.sub acc,"), "no 64-bit loop-carried accumulator\n\(text)")
        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i64(10), .i64(3), .i32(0)]) == [.i64(7)])
            #expect(try run([.i64(0), .i64(1), .i32(0)]) == [.i64(UInt64.max)])
        }
    }

    /// Nested parameterised loops. Each one is seeded independently; the outer
    /// one's back edge is behind the inner loop's header label, so it undoes
    /// its own fold and the inner one keeps the register.
    @Test
    func nestedLoopsWithParameters() throws {
        let wat = """
            (module
                (func (export "run") (param $n i32) (param $m i32) (result i32)
                    (local $i i32) (local $j i32)
                    (local.set $i (local.get $n))
                    (i32.const 0)
                    (loop $outer (param i32) (result i32)
                        (local.set $j (local.get $m))
                        (loop $inner (param i32) (result i32)
                            (i32.add (local.get $j))
                            (local.set $j (i32.sub (local.get $j) (i32.const 1)))
                            (br_if $inner (local.get $j))
                        )
                        (local.set $i (i32.sub (local.get $i) (i32.const 1)))
                        (br_if $outer (local.get $i))
                    )
                )
            )
            """
        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            // n outer iterations, each adding m + (m-1) + ... + 1
            for (n, m) in [(1, 1), (2, 3), (5, 4), (3, 7)] as [(UInt32, UInt32)] {
                let inner = (m * (m + 1)) / 2
                #expect(try run([.i32(n), .i32(m)])[0].i32 == n * inner, "n=\(n) m=\(m)")
            }
        }
    }

    /// Only the *last* parameter -- the top of the operand stack at the header,
    /// i.e. the one the body's first instruction pops -- is a candidate.
    @Test
    func aLoopWithTwoParameters() throws {
        let wat = """
            (module
                (func (export "run") (param $a i32) (param $b i32) (param $c i32) (result i32)
                    (local.get $a)
                    (local.get $b)
                    (loop $continue (param i32 i32) (result i32 i32)
                        (i32.add (local.get $a))
                        (br_if $continue (local.get $c))
                    )
                    (i32.add)
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("= acc = i32.add acc,"), "the last parameter was not carried\n\(text)")
        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            // One iteration, `c` being zero: (a, b) -> (a, b + a), then a + b + a.
            #expect(try run([.i32(3), .i32(4), .i32(0)]) == [.i32(10)])
            #expect(try run([.i32(0), .i32(0), .i32(0)]) == [.i32(0)])
        }
    }

    /// A body that calls a function cannot carry the accumulator: every handler
    /// with a real call hands on an indeterminate one
    /// (`WASMKIT_DEAD_ACCUMULATORS`). The fold must be undone, not refilled.
    @Test
    func aLoopWhoseBodyCallsAFunctionMustNotCarry() throws {
        let wat = """
            (module
                (func $side (result i32) (i32.const 0))
                (func (export "run") (param $n i32) (result i32)
                    (local.get $n)
                    (loop $continue (param i32) (result i32)
                        (i32.sub (i32.const 1))
                        (local.tee $n)
                        (drop (call $side))
                        (br_if $continue (local.get $n))
                    )
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(!text.contains("= acc = "), "carried the accumulator across a call\n\(text)")
        #expect(text.contains("i32.sub reg:"), "the header was not reverted to its slot form\n\(text)")
        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i32(1)]) == [.i32(0)])
            #expect(try run([.i32(50)]) == [.i32(0)])
        }
    }

    /// A `br_table` back edge cannot carry it either: `brTable`'s handler
    /// contains a real call, so it hands on an indeterminate accumulator.
    @Test
    func aBrTableBackEdgeMustNotCarry() throws {
        let wat = """
            (module
                (func (export "run") (param $n i32) (result i32)
                    (block $exit (result i32)
                        (local.get $n)
                        (loop $continue (param i32) (result i32)
                            (i32.sub (i32.const 1))
                            (local.tee $n)
                            (local.get $n)
                            (br_table $continue $exit))))
            )
            """
        let text = try Self.dump(wat)
        #expect(!text.contains("= acc = "), "carried the accumulator across a br_table\n\(text)")
        #expect(text.contains("i32.sub reg:"), "the header was not reverted to its slot form\n\(text)")
        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            // Index 0 goes round the loop, anything else leaves it, so the loop
            // runs until the counter is not zero -- i.e. exactly twice from 1.
            #expect(try run([.i32(1)]) == [.i32(0xffff_ffff)])
            #expect(try run([.i32(2)]) == [.i32(1)])
            #expect(try run([.i32(5)]) == [.i32(4)])
        }
    }

    /// A back edge out of a `try_table` unwinds exception handlers first, and
    /// `catchHandlersEnd` hands on an indeterminate accumulator too.
    @Test
    func aBackEdgeBehindAnUnwindMustNotCarry() throws {
        let wat = """
            (module
                (func (export "run") (param $n i32) (result i32)
                    (block $done
                        (local.get $n)
                        (loop $continue (param i32) (result i32)
                            (i32.sub (i32.const 1))
                            (local.tee $n)
                            (try_table (param i32) (result i32) (catch_all $done)
                                (br_if $continue (local.get $n))))
                        (drop))
                    (local.get $n))
            )
            """
        let text = try Self.dump(wat)
        #expect(!text.contains("= acc = "), "carried the accumulator behind an unwind\n\(text)")
        #expect(text.contains("i32.sub reg:"), "the header was not reverted to its slot form\n\(text)")
        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i32(1)]) == [.i32(0)])
            #expect(try run([.i32(20)]) == [.i32(0)])
        }
    }

    /// A body whose first instruction does *not* pop the loop parameter never
    /// takes the accumulator in the first place; the loop is compiled exactly
    /// as it was before, apart from the (dead) seed on the entry edge.
    @Test
    func aBodyThatDoesNotConsumeTheParameterFirstIsUnchanged() throws {
        let wat = """
            (module
                (func (export "run") (param $n i32) (result i32)
                    (local $i i32)
                    (local.set $i (local.get $n))
                    (i32.const 0)
                    (loop $continue (param i32) (result i32)
                        (local.set $i (i32.sub (local.get $i) (i32.const 1)))
                        (i32.add (local.get $i))
                        (br_if $continue (local.get $i))
                    )
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(
            !Self.carriesTheLoopParameter(text),
            "took the accumulator from a later instruction\n\(text)")
        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            for n in [1, 2, 5, 10] as [UInt32] {
                var sum: UInt32 = 0
                var i = n
                while true {
                    i &-= 1
                    sum &+= i
                    if i == 0 { break }
                }
                #expect(try run([.i32(n)])[0].i32 == sum, "n = \(n)")
            }
        }
    }

    /// A loop with no parameters at all -- the shape every LLVM-compiled guest
    /// emits, `fibonacci-iter` included -- is untouched: no seed, no fold.
    @Test
    func aLoopWithoutParametersIsUntouched() throws {
        let wat = """
            (module
                (func (export "run") (param $n i64) (result i64)
                    (local $a i64) (local $b i64) (local $i i64)
                    (local.set $a (i64.const 0))
                    (local.set $b (i64.const 1))
                    (local.set $i (local.get $n))
                    (block $break
                        (br_if $break (i64.eqz (local.get $i)))
                        (loop $continue
                            (i64.add (local.get $a) (local.get $b))
                            (local.set $a (local.get $b))
                            (local.set $b)
                            (local.set $i (i64.sub (local.get $i) (i64.const 1)))
                            (br_if $continue (i64.ne (local.get $i) (i64.const 0)))
                        )
                    )
                    (local.get $a)
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(!text.contains("acc = copy reg:"), "a parameterless loop was seeded\n\(text)")
        #expect(
            !Self.carriesTheLoopParameter(text),
            "a parameterless loop took the accumulator\n\(text)")
        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i64(0)]) == [.i64(0)])
            #expect(try run([.i64(1)]) == [.i64(1)])
            #expect(try run([.i64(10)]) == [.i64(55)])
            #expect(try run([.i64(90)]) == [.i64(2_880_067_194_370_816_120)])
        }
    }

    /// A loop with two back edges, one of them behind a pinned label. The
    /// second edge cannot deliver the register, so the fold is undone and both
    /// edges go back to the slot -- which is what they were writing all along.
    @Test
    func aLoopWithTwoBackEdges() throws {
        let wat = """
            (module
                (func (export "run") (param $n i32) (result i32)
                    (local.get $n)
                    (loop $continue (param i32) (result i32)
                        (i32.sub (i32.const 1))
                        (local.tee $n)
                        (block $skip (param i32) (result i32)
                            (br_if $skip (local.get $n))
                            (br $continue))))
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("i32.sub reg:"), "the header was not reverted to its slot form\n\(text)")
        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            // Leaves the loop as soon as the counter is non-zero.
            #expect(try run([.i32(5)]) == [.i32(4)])
            #expect(try run([.i32(1)]) == [.i32(0xffff_ffff)])
        }
    }

    /// Every one of the 22 `<t><op>FromAccToAcc` opcodes is reachable, so no
    /// entry of the stage 1b ISA table is dead.
    @Test
    func everyLoopCarriedFormIsReachable() throws {
        let ops = [
            "add", "sub", "mul", "and", "or", "xor", "shl", "shr_s", "shr_u", "rotl", "rotr",
        ]
        for type in ["i32", "i64"] {
            for op in ops {
                let wat = """
                    (module
                        (func (export "run") (param $n \(type)) (param $k \(type)) (param $c i32) (result \(type))
                            (local.get $n)
                            (loop $continue (param \(type)) (result \(type))
                                (\(type).\(op) (local.get $k))
                                (local.tee $n)
                                (br_if $continue (local.get $c))
                            )
                        )
                    )
                    """
                let text = try Self.dump(wat)
                #expect(
                    text.contains("= acc = \(type).\(op) acc,"),
                    "\(type).\(op) has no loop-carried form\n\(text)")
                try Self.withInstances(wat) { instance in
                    let run = try #require(instance.exports[function: "run"])
                    let args: [Value] =
                        type == "i32"
                        ? [.i32(0xdead_beef), .i32(5), .i32(0)]
                        : [.i64(0xdead_beef_cafe_f00d), .i64(5), .i32(0)]
                    _ = try run(args)
                }
            }
        }
    }
}
