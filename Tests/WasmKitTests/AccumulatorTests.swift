import Testing
import WAT

@_spi(OnlyForCLI) @testable import WasmKit

/// Tests for the integer accumulator forms (issue 012 stage 1).
///
/// A value produced by one instruction and popped by the very next one travels
/// in the `ireg` register instead of through a frame slot: the producer is
/// re-emitted as `<op>ToAcc` (no result slot) and the consumer as
/// `<op>FromAcc` (no left operand slot), or `<op>InAcc` when it is itself the
/// producer for the next link.
///
/// Three things have to hold, and each has its own group below:
///
/// 1. **Exact semantics.** The accumulator holds the value in the slot
///    representation -- an `i32` zero-extended into 64 bits -- so splitting a
///    chain at any point must give bit-identical results to the plain
///    instructions. Every operation is exercised at the boundary values and at
///    shift amounts around and far past the width.
/// 2. **The fold happens where it should and only there.** The producer must be
///    the immediately preceding instruction, no label may separate the two, and
///    a two-operation superinstruction (issue 022) still wins when the ISA has
///    one for the pair -- it removes the same round trip *and* a dispatch.
/// 3. **The accumulator is dead everywhere else.** The direct-threaded ABI hands
///    the next handler an *indeterminate* value whenever a handler contains a
///    real call (`WASMKIT_DEAD_ACCUMULATORS` in `_CWasmKit.h`), which is only
///    sound because a folded pair is emitted back to back. The edge tests below
///    put a call, a host call that traps, a label, a `try_table` and a trapping
///    instruction between a producer and its consumer, and check the values that
///    come out.
@Suite
struct AccumulatorTests {

    // MARK: - The operation model

    /// The 11 non-trapping integer binary operations, i.e. exactly the set
    /// `Instruction.intAccBinOps` builds accumulator forms for. Spelled out here
    /// so that dropping one from the ISA fails a test rather than silently
    /// shrinking the matrix.
    enum IntOp: String, CaseIterable {
        case add, sub, mul, and, or, xor, shl
        case shrS = "shr_s"
        case shrU = "shr_u"
        case rotl, rotr

        var wat: String { rawValue }

        var isCommutative: Bool {
            switch self {
            case .add, .mul, .and, .or, .xor: return true
            case .sub, .shl, .shrS, .shrU, .rotl, .rotr: return false
            }
        }

        /// The reference implementation on the raw unsigned representation.
        /// Written out here rather than reusing WasmKit's own helpers, so that a
        /// change to those cannot make the test agree with a bug.
        func apply<T: FixedWidthInteger & UnsignedInteger>(_ a: T, _ b: T) -> T {
            let width = T(T.bitWidth)
            switch self {
            case .add: return a &+ b
            case .sub: return a &- b
            case .mul: return a &* b
            case .and: return a & b
            case .or: return a | b
            case .xor: return a ^ b
            case .shl: return a << (b % width)
            case .shrU: return a >> (b % width)
            case .shrS:
                // An arithmetic shift of the two's-complement interpretation.
                let s = b % width
                if T.bitWidth == 32 {
                    let v = Int32(bitPattern: UInt32(truncatingIfNeeded: a)) >> Int32(s)
                    return T(truncatingIfNeeded: UInt32(bitPattern: v))
                } else {
                    let v = Int64(bitPattern: UInt64(truncatingIfNeeded: a)) >> Int64(s)
                    return T(truncatingIfNeeded: UInt64(bitPattern: v))
                }
            case .rotl:
                let s = b % width
                return (a << s) | (a >> (width - s))
            case .rotr:
                let s = b % width
                return (a >> s) | (a << (width - s))
            }
        }
    }

    /// The partner operation used on the other end of every folded pair.
    ///
    /// `rotr` appears in neither the `i32` nor the `i64` superinstruction table
    /// (`Instruction.intBinBinOps`), in either position, so a pair containing it
    /// can never be folded into a superinstruction -- which is what leaves the
    /// accumulator path as the one that fires. Any change to that table that
    /// adds a `rotr` pair will show up as a failure of
    /// `everyAccumulatorFormIsReachable`.
    static let partner = IntOp.rotr

    // MARK: - Values

    static let i32Values: [UInt32] = [
        0, 1, 0xFFFF_FFFF, 0x8000_0000, 0x7FFF_FFFF, 31, 32, 0xDEAD_BEEF,
    ]
    static let i64Values: [UInt64] = [
        0, 1, 0xFFFF_FFFF_FFFF_FFFF, 0x8000_0000_0000_0000, 0x7FFF_FFFF_FFFF_FFFF,
        63, 64, 0xDEAD_BEEF_CAFE_F00D,
    ]
    /// Shift and rotate amounts at, just below and far past the width, in both
    /// operand roles.
    static let i32Extra: [(UInt32, UInt32, UInt32)] = [
        (0xDEAD_BEEF, 33, 1), (0xDEAD_BEEF, 63, 1), (0xDEAD_BEEF, 255, 1),
        (0xDEAD_BEEF, 0xFFFF_FFFF, 1), (1, 32, 0xDEAD_BEEF), (1, 0, 0xDEAD_BEEF),
        (0x8000_0000, 1, 0x8000_0000), (0xFFFF_FFFF, 0xFFFF_FFFF, 0xFFFF_FFFF),
    ]
    static let i64Extra: [(UInt64, UInt64, UInt64)] = [
        (0xDEAD_BEEF_CAFE_F00D, 65, 1), (0xDEAD_BEEF_CAFE_F00D, 127, 1),
        (0xDEAD_BEEF_CAFE_F00D, 0xFFFF_FFFF_FFFF_FFFF, 1),
        (1, 64, 0xDEAD_BEEF_CAFE_F00D), (1, 0, 0xDEAD_BEEF_CAFE_F00D),
        (0x8000_0000_0000_0000, 1, 0x8000_0000_0000_0000),
        (0xFFFF_FFFF_FFFF_FFFF, 0xFFFF_FFFF_FFFF_FFFF, 0xFFFF_FFFF_FFFF_FFFF),
    ]

    static func triples<T: FixedWidthInteger & UnsignedInteger>(
        _ values: [T], _ extra: [(T, T, T)]
    ) -> [(T, T, T)] {
        var result = extra
        for a in values {
            for b in values {
                for c in values { result.append((a, b, c)) }
            }
        }
        return result
    }

    // MARK: - Helpers

    static func dump(_ wat: String) throws -> String {
        try FusedCompareBranchTests.dump(wat)
    }
    /// Runs `body` against an instance under **both** threading models, so the
    /// direct-threaded handler and the token-threaded switch arm of every new
    /// opcode are both exercised.
    static func withInstances(_ wat: String, _ body: (Instance) throws -> Void) throws {
        try FusedCompareBranchTests.withInstances(wat, body)
    }

    // MARK: - 1. Semantics of a folded pair

    /// `(t.rotr (t.<op> a b) c)`  -- `<op>` produces into the accumulator.
    /// `(t.<op> (t.rotr a b) c)`  -- `<op>` consumes from the accumulator.
    /// `(t.rotr (t.<op> (t.rotr a b) c) d)` -- `<op>` is a chain link.
    static func module(_ type: String, _ op: IntOp, onRight: Bool) -> String {
        let t = type
        let p = partner.wat
        func consume(_ inner: String, _ o: String) -> String {
            onRight
                ? "(\(t).\(o) (local.get $c) \(inner))"
                : "(\(t).\(o) \(inner) (local.get $c))"
        }
        return """
            (module
                ;; `<op>` writes the accumulator, `rotr` reads it.
                (func (export "produce") (param $a \(t)) (param $b \(t)) (param $c \(t)) (result \(t))
                    (\(t).\(p) (\(t).\(op.wat) (local.get $a) (local.get $b)) (local.get $c))
                )
                ;; `rotr` writes the accumulator, `<op>` reads it (left or right).
                (func (export "consume") (param $a \(t)) (param $b \(t)) (param $c \(t)) (result \(t))
                    \(consume("(\(t).\(p) (local.get $a) (local.get $b))", op.wat))
                )
                ;; The same computation with the intermediate parked in a local,
                ;; which keeps both plain instructions.
                (func (export "produceRef") (param $a \(t)) (param $b \(t)) (param $c \(t)) (result \(t))
                    (local $t \(t))
                    (local.set $t (\(t).\(op.wat) (local.get $a) (local.get $b)))
                    (\(t).\(p) (local.get $t) (local.get $c))
                )
                (func (export "consumeRef") (param $a \(t)) (param $b \(t)) (param $c \(t)) (result \(t))
                    (local $t \(t))
                    (local.set $t (\(t).\(p) (local.get $a) (local.get $b)))
                    \(consume("(local.get $t)", op.wat))
                )
            )
            """
    }

    private static func check<T: FixedWidthInteger & UnsignedInteger>(
        _ type: String, _ op: IntOp, onRight: Bool, triples: [(T, T, T)],
        makeValue: (T) -> Value, readValue: (Value) -> T
    ) throws {
        let wat = module(type, op, onRight: onRight)
        let text = try dump(wat)

        // Structure. `produce` always folds: the consumer takes the value on the
        // left. `consume` folds on the right only when the consumer commutes,
        // because the accumulator forms read it on the left and a swap is the
        // only way to get it there.
        #expect(
            text.contains("acc = \(type).\(op.wat) reg:"),
            "\(type).\(op.wat) did not produce into the accumulator\n\(text)")
        // Skipped when `op` *is* the partner operation: both functions then use
        // the same opcode, so the dump cannot say which of the two produced the
        // match. The semantic check below still covers it.
        if op != partner {
            let consumesOnLeft = !onRight || op.isCommutative
            #expect(
                text.contains("= \(type).\(op.wat) acc,") == consumesOnLeft,
                "\(type).\(op.wat) right=\(onRight): expected consume-from-acc = \(consumesOnLeft)\n\(text)"
            )
        }

        try withInstances(wat) { instance in
            let produce = try #require(instance.exports[function: "produce"])
            let consume = try #require(instance.exports[function: "consume"])
            let produceRef = try #require(instance.exports[function: "produceRef"])
            let consumeRef = try #require(instance.exports[function: "consumeRef"])
            var failure: String?
            for (a, b, c) in triples {
                let args = [makeValue(a), makeValue(b), makeValue(c)]

                let producedExpected = partner.apply(op.apply(a, b), c)
                let produced = readValue(try produce(args)[0])
                let producedRef = readValue(try produceRef(args)[0])

                let inner = partner.apply(a, b)
                let consumedExpected = onRight ? op.apply(c, inner) : op.apply(inner, c)
                let consumed = readValue(try consume(args)[0])
                let consumedRef = readValue(try consumeRef(args)[0])

                if produced != producedExpected || producedRef != producedExpected
                    || consumed != consumedExpected || consumedRef != consumedExpected
                {
                    failure =
                        "\(type).\(op.wat) right=\(onRight) a=\(a) b=\(b) c=\(c): "
                        + "produce \(produced)/\(producedRef) expected \(producedExpected), "
                        + "consume \(consumed)/\(consumedRef) expected \(consumedExpected)"
                    break
                }
            }
            #expect(failure == nil, "\(failure ?? "")")
        }
    }

    @Test(arguments: AccumulatorTests.IntOp.allCases, [false, true])
    func accumulatorFormMatchesTheSlotForm(_ op: IntOp, _ onRight: Bool) throws {
        try Self.check(
            "i32", op, onRight: onRight, triples: Self.triples(Self.i32Values, Self.i32Extra),
            makeValue: { .i32($0) }, readValue: { $0.i32 })
        try Self.check(
            "i64", op, onRight: onRight, triples: Self.triples(Self.i64Values, Self.i64Extra),
            makeValue: { .i64($0) }, readValue: { $0.i64 })
    }

    /// A chain of three uses the middle form, which writes no frame slot at all.
    @Test
    func chainOfThreeUsesTheChainingForm() throws {
        let wat = """
            (module
                (func (export "f") (param $a i32) (param $b i32) (param $c i32) (param $d i32) (result i32)
                    (i32.rotr (i32.xor (i32.rotr (local.get $a) (local.get $b)) (local.get $c)) (local.get $d))
                )
                (func (export "ref") (param $a i32) (param $b i32) (param $c i32) (param $d i32) (result i32)
                    (local $t i32) (local $u i32)
                    (local.set $t (i32.rotr (local.get $a) (local.get $b)))
                    (local.set $u (i32.xor (local.get $t) (local.get $c)))
                    (i32.rotr (local.get $u) (local.get $d))
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("acc = i32.rotr reg:"), "no producer form\n\(text)")
        #expect(text.contains("acc = i32.xor acc,"), "no chaining form\n\(text)")
        #expect(text.contains("= i32.rotr acc,"), "no consumer form\n\(text)")
        try Self.withInstances(wat) { instance in
            let f = try #require(instance.exports[function: "f"])
            let ref = try #require(instance.exports[function: "ref"])
            for a in Self.i32Values {
                for b in Self.i32Values {
                    let args: [Value] = [.i32(a), .i32(b), .i32(0xCAFE_BABE), .i32(b)]
                    #expect(try f(args)[0].i32 == (try ref(args)[0].i32))
                }
            }
        }
    }

    // MARK: - 2. Where the fold must not happen

    /// A superinstruction removes the same round trip *and* a dispatch, so it
    /// must win. `i32.shl -> i32.add` has one; the accumulator must not take it.
    @Test
    func superinstructionWinsOverTheAccumulator() throws {
        let wat = """
            (module
                (func (export "f") (param $a i32) (param $b i32) (param $c i32) (result i32)
                    (i32.add (i32.shl (local.get $a) (local.get $b)) (local.get $c))
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("i32.shl.add "), "the superinstruction was not emitted\n\(text)")
        #expect(!text.contains("acc = i32.shl"), "the accumulator preempted the superinstruction\n\(text)")
    }

    /// The same, one link later: an accumulator pair already emitted must be
    /// undone when the next instruction can form a superinstruction with the
    /// consumer. `i32.rotr -> i32.shl` folds into the accumulator, and then
    /// `i32.shl -> i32.add` is a superinstruction, so the pair is given back.
    @Test
    func aSuperinstructionUndoesAnAccumulatorPair() throws {
        let wat = """
            (module
                (func (export "f") (param $a i32) (param $b i32) (param $c i32) (param $d i32) (result i32)
                    (i32.add (i32.shl (i32.rotr (local.get $a) (local.get $b)) (local.get $c)) (local.get $d))
                )
                (func (export "ref") (param $a i32) (param $b i32) (param $c i32) (param $d i32) (result i32)
                    (local $t i32) (local $u i32)
                    (local.set $t (i32.rotr (local.get $a) (local.get $b)))
                    (local.set $u (i32.shl (local.get $t) (local.get $c)))
                    (i32.add (local.get $u) (local.get $d))
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("i32.shl.add "), "the superinstruction was not restored\n\(text)")
        // Only in the folded function: `ref` writes its intermediates into
        // locals, which issue 031 legitimately hands on in `ireg` while still
        // writing their slots.
        let folded = try #require(text.components(separatedBy: "==== Function[1]").first)
        #expect(!folded.contains("acc = "), "an accumulator form survived\n\(text)")
        try Self.withInstances(wat) { instance in
            let f = try #require(instance.exports[function: "f"])
            let ref = try #require(instance.exports[function: "ref"])
            for a in Self.i32Values {
                let args: [Value] = [.i32(a), .i32(5), .i32(3), .i32(0x1234_5678)]
                #expect(try f(args)[0].i32 == (try ref(args)[0].i32))
            }
        }
    }

    /// An intermediate read twice is not dead, so it must keep its slot.
    @Test
    func aLiveIntermediateIsNotFolded() throws {
        let wat = """
            (module
                (func (export "f") (param $a i32) (param $b i32) (param $c i32) (result i32)
                    (local $t i32)
                    (local.set $t (i32.rotr (local.get $a) (local.get $b)))
                    (i32.xor (i32.xor (local.get $t) (local.get $c)) (local.get $t))
                )
            )
            """
        let text = try Self.dump(wat)
        // Issue 031: the intermediate *may* travel in `ireg` to its first
        // reader, but only in the form that still writes the slot -- the second
        // reader loads it from there.
        #expect(
            !text.contains("acc = i32.rotr") || text.contains("= acc = i32.rotr"),
            "a live intermediate lost its slot\n\(text)")
        #expect(text.contains("i32.xor acc, reg:0"), "the second read moved\n\(text)")
    }

    /// A label pinned between the producer and the consumer means control can
    /// reach the consumer without having run the producer, so the rewind is
    /// refused and both keep their slot form.
    @Test
    func aLabelBetweenProducerAndConsumerBlocksTheFold() throws {
        let wat = """
            (module
                (func (export "f") (param $a i32) (param $b i32) (param $c i32) (result i32)
                    (local $t i32)
                    (local.set $t (i32.rotr (local.get $a) (local.get $b)))
                    (block (br 0))
                    (i32.xor (local.get $t) (local.get $c))
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(!text.contains("acc = "), "folded across a label\n\(text)")
        try Self.withInstances(wat) { instance in
            let f = try #require(instance.exports[function: "f"])
            #expect(try f([.i32(0xDEAD_BEEF), .i32(7), .i32(0x1111_1111)])[0].i32 == (0xDEAD_BEEF as UInt32).rotated(7) ^ 0x1111_1111)
        }
    }

    // MARK: - 3. Fused compare + branch reading the accumulator

    @Test
    func fusedCompareBranchReadsTheAccumulator() throws {
        let wat = """
            (module
                (func (export "f") (param $a i32) (param $b i32) (param $c i32) (result i32)
                    (block
                        (br_if 0 (i32.lt_u (i32.rotr (local.get $a) (local.get $b)) (local.get $c)))
                        (return (i32.const 0))
                    )
                    (i32.const 1)
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("acc = i32.rotr reg:"), "the producer did not write the accumulator\n\(text)")
        #expect(text.contains("br_if.i32.lt_u acc,"), "the branch did not read the accumulator\n\(text)")
        try Self.withInstances(wat) { instance in
            let f = try #require(instance.exports[function: "f"])
            for a in Self.i32Values {
                for c in Self.i32Values {
                    let expected: UInt32 = (a as UInt32).rotated(3) < c ? 1 : 0
                    #expect(try f([.i32(a), .i32(3), .i32(c)])[0].i32 == expected)
                }
            }
        }
    }

    /// When the produced value is the comparison's *right* operand, the
    /// predicate is swapped rather than a second opcode family being added.
    @Test
    func aComparisonSwapsWhenTheAccumulatorIsOnTheRight() throws {
        let wat = """
            (module
                (func (export "f") (param $a i32) (param $b i32) (param $c i32) (result i32)
                    (block
                        (br_if 0 (i32.lt_u (local.get $c) (i32.rotr (local.get $a) (local.get $b))))
                        (return (i32.const 0))
                    )
                    (i32.const 1)
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("br_if.i32.gt_u acc,"), "the predicate was not swapped\n\(text)")
        try Self.withInstances(wat) { instance in
            let f = try #require(instance.exports[function: "f"])
            for a in Self.i32Values {
                for c in Self.i32Values {
                    let expected: UInt32 = c < (a as UInt32).rotated(3) ? 1 : 0
                    #expect(try f([.i32(a), .i32(3), .i32(c)])[0].i32 == expected)
                }
            }
        }
    }

    /// The `if` form uses the complementary polarity, so it must come out as
    /// `br_if.i32.ge_u`.
    @Test
    func anIfComplementsTheAccumulatorComparison() throws {
        let wat = """
            (module
                (func (export "f") (param $a i32) (param $b i32) (param $c i32) (result i32)
                    (if (result i32) (i32.lt_u (i32.rotr (local.get $a) (local.get $b)) (local.get $c))
                        (then (i32.const 11)) (else (i32.const 22)))
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("br_if.i32.ge_u acc,"), "the `if` did not use the accumulator\n\(text)")
        try Self.withInstances(wat) { instance in
            let f = try #require(instance.exports[function: "f"])
            for a in Self.i32Values {
                for c in Self.i32Values {
                    let expected: UInt32 = (a as UInt32).rotated(3) < c ? 11 : 22
                    #expect(try f([.i32(a), .i32(3), .i32(c)])[0].i32 == expected)
                }
            }
        }
    }

    /// A raw arithmetic result used directly as a truth value.
    @Test
    func aBranchOnAProducedConditionReadsTheAccumulator() throws {
        let wat = """
            (module
                (func (export "brif") (param $a i32) (param $b i32) (result i32)
                    (block
                        (br_if 0 (i32.rotr (local.get $a) (local.get $b)))
                        (return (i32.const 0))
                    )
                    (i32.const 1)
                )
                (func (export "iff") (param $a i32) (param $b i32) (result i32)
                    (if (result i32) (i32.rotr (local.get $a) (local.get $b))
                        (then (i32.const 11)) (else (i32.const 22)))
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("br_if acc,"), "no `br_if acc`\n\(text)")
        #expect(text.contains("br_if_not acc,"), "no `br_if_not acc`\n\(text)")
        try Self.withInstances(wat) { instance in
            let brif = try #require(instance.exports[function: "brif"])
            let iff = try #require(instance.exports[function: "iff"])
            for a in Self.i32Values {
                let truth = (a as UInt32).rotated(3) != 0
                #expect(try brif([.i32(a), .i32(3)])[0].i32 == (truth ? 1 : 0))
                #expect(try iff([.i32(a), .i32(3)])[0].i32 == (truth ? 11 : 22))
            }
        }
    }

    /// `global.get` feeding an arithmetic operation: `counter-global`'s loop.
    @Test
    func globalGetLoadsStraightIntoTheAccumulator() throws {
        let wat = """
            (module
                (global $g (mut i32) (i32.const 0))
                (func (export "run") (param $n i32) (result i32)
                    (global.set $g (local.get $n))
                    (loop $continue
                        (br_if $continue
                            (global.set $g (i32.sub (global.get $g) (i32.const 1)))
                            (global.get $g)))
                    (return (global.get $g))
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("acc = global.get "), "the global was not read into the accumulator\n\(text)")
        #expect(text.contains("= i32.sub acc,"), "the subtraction did not read the accumulator\n\(text)")
        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i32(1000)])[0].i32 == 0)
            #expect(try run([.i32(1)])[0].i32 == 0)
        }
    }

    // MARK: - 4. Edges: the accumulator must be dead across them

    /// A call sits between the producer and the value's use. The handler for a
    /// call hands the next handler an indeterminate accumulator, so the fold
    /// must not have happened -- and the value must survive in its slot.
    @Test
    func aCallBetweenProducerAndConsumerKeepsTheValue() throws {
        let wat = """
            (module
                (func $side (result i32) (i32.const 7))
                (func (export "f") (param $a i32) (param $b i32) (param $c i32) (result i32)
                    (local $t i32)
                    (local.set $t (i32.rotr (local.get $a) (local.get $b)))
                    (drop (call $side))
                    (i32.xor (local.get $t) (local.get $c))
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(!text.contains("acc = "), "folded across a call\n\(text)")
        try Self.withInstances(wat) { instance in
            let f = try #require(instance.exports[function: "f"])
            for a in Self.i32Values {
                let expected = (a as UInt32).rotated(5) ^ 0x0F0F_0F0F
                #expect(try f([.i32(a), .i32(5), .i32(0x0F0F_0F0F)])[0].i32 == expected)
            }
        }
    }

    /// A host call that traps, caught by the caller of `invoke`: the frame is
    /// torn down through the exception path, which restarts the handler chain
    /// with a zeroed accumulator. Re-invoking must give the right answer.
    @Test
    func aTrappingHostCallLeavesTheEngineUsable() throws {
        let wat = """
            (module
                (import "env" "boom" (func $boom (param i32) (result i32)))
                (func (export "trapping") (param $a i32) (param $b i32) (result i32)
                    (i32.xor (i32.rotr (local.get $a) (local.get $b)) (call $boom (local.get $a)))
                )
                (func (export "plain") (param $a i32) (param $b i32) (param $c i32) (result i32)
                    (i32.xor (i32.rotr (local.get $a) (local.get $b)) (local.get $c))
                )
            )
            """
        struct Boom: Error {}
        for model in [EngineConfiguration.ThreadingModel.direct, .token] {
            let module = try parseWasm(bytes: wat2wasm(wat))
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: model)))
            let boom = Function(store: store, parameters: [.i32], results: [.i32]) { _, _ in
                throw Boom()
            }
            let instance = try module.instantiate(store: store, imports: ["env": ["boom": boom]])
            let trapping = try #require(instance.exports[function: "trapping"])
            let plain = try #require(instance.exports[function: "plain"])
            #expect(throws: (any Error).self) { _ = try trapping([.i32(0xDEAD_BEEF), .i32(3)]) }
            // The engine is still usable and the accumulator path still correct.
            let expected = (0xDEAD_BEEF as UInt32).rotated(3) ^ 0x1234_5678
            #expect(try plain([.i32(0xDEAD_BEEF), .i32(3), .i32(0x1234_5678)])[0].i32 == expected)
        }
    }

    /// A `try_table` whose body traps: the branch out of it runs
    /// `catchHandlersEnd`, and execution resumes at a landing pad, which is a
    /// label. A folded pair on either side must still compute the right value.
    @Test
    func aTryTableEdgeKeepsTheValue() throws {
        let wat = """
            (module
                (tag $t)
                (func $thrower (throw $t))
                (func (export "f") (param $a i32) (param $b i32) (param $c i32) (result i32)
                    (local $r i32)
                    (local.set $r (i32.xor (i32.rotr (local.get $a) (local.get $b)) (local.get $c)))
                    (block $caught
                        (try_table (catch_all $caught)
                            (call $thrower))
                        (return (i32.const -1))
                    )
                    (i32.xor (i32.rotr (local.get $a) (local.get $b)) (local.get $r))
                )
            )
            """
        try Self.withInstances(wat) { instance in
            let f = try #require(instance.exports[function: "f"])
            for a in Self.i32Values {
                let inner = (a as UInt32).rotated(3)
                let r = inner ^ 0x5555_5555
                #expect(try f([.i32(a), .i32(3), .i32(0x5555_5555)])[0].i32 == inner ^ r)
            }
        }
    }

    /// A trapping instruction between the producer and the consumer. `i32.div_s`
    /// has no accumulator form on purpose, so the value must be back in its slot
    /// by the time the division runs.
    @Test
    func aTrappingInstructionBetweenTheTwoKeepsTheValue() throws {
        let wat = """
            (module
                (func (export "f") (param $a i32) (param $b i32) (param $d i32) (result i32)
                    (local $t i32)
                    (local.set $t (i32.rotr (local.get $a) (local.get $b)))
                    (i32.xor (local.get $t) (i32.div_s (local.get $a) (local.get $d)))
                )
            )
            """
        try Self.withInstances(wat) { instance in
            let f = try #require(instance.exports[function: "f"])
            let a: UInt32 = 0xDEAD_BEEF
            let expected = a.rotated(3) ^ UInt32(bitPattern: Int32(bitPattern: a) / 3)
            #expect(try f([.i32(a), .i32(3), .i32(3)])[0].i32 == expected)
            #expect(throws: (any Error).self) { _ = try f([.i32(a), .i32(3), .i32(0)]) }
        }
    }

    // MARK: - 5. Consumers other than arithmetic and branches

    /// `local.set`, `global.set`, a memory store and `return` all take the value
    /// out of a slot; the producer therefore keeps its slot form and the answer
    /// must be unchanged.
    @Test
    func slotConsumersStillSeeTheValue() throws {
        let wat = """
            (module
                (memory 1)
                (global $g (mut i32) (i32.const 0))
                (func (export "localSet") (param $a i32) (param $b i32) (result i32)
                    (local $t i32)
                    (local.set $t (i32.rotr (local.get $a) (local.get $b)))
                    (local.get $t)
                )
                (func (export "globalSet") (param $a i32) (param $b i32) (result i32)
                    (global.set $g (i32.rotr (local.get $a) (local.get $b)))
                    (global.get $g)
                )
                (func (export "store") (param $a i32) (param $b i32) (result i32)
                    (i32.store (i32.const 16) (i32.rotr (local.get $a) (local.get $b)))
                    (i32.load (i32.const 16))
                )
                (func (export "ret") (param $a i32) (param $b i32) (result i32)
                    (return (i32.rotr (local.get $a) (local.get $b)))
                )
            )
            """
        try Self.withInstances(wat) { instance in
            for name in ["localSet", "globalSet", "store", "ret"] {
                let f = try #require(instance.exports[function: name])
                for a in Self.i32Values {
                    #expect(
                        try f([.i32(a), .i32(3)])[0].i32 == (a as UInt32).rotated(3),
                        "\(name) with a=\(a)")
                }
            }
        }
    }

    // MARK: - 6. Coverage

    /// Every accumulator opcode the ISA declares is reachable from some module.
    ///
    /// The three forms of each operation are covered by the matrix above; this
    /// asserts it in one place so that an operation added to `intAccBinOps`
    /// without a translator path shows up as a failure.
    @Test
    func everyAccumulatorFormIsReachable() throws {
        for type in ["i32", "i64"] {
            for op in IntOp.allCases {
                let text = try Self.dump(Self.module(type, op, onRight: false))
                #expect(
                    text.contains("acc = \(type).\(op.wat) reg:"),
                    "\(type).\(op.wat) has no producing form in the corpus\n\(text)")
                #expect(
                    text.contains("= \(type).\(op.wat) acc,"),
                    "\(type).\(op.wat) has no consuming form in the corpus\n\(text)")
            }
            // The chaining form, once per width.
            let chain = """
                (module
                    (func (export "f") (param $a \(type)) (param $b \(type)) (param $c \(type)) (param $d \(type)) (result \(type))
                        (\(type).rotr (\(type).xor (\(type).rotr (local.get $a) (local.get $b)) (local.get $c)) (local.get $d))
                    )
                )
                """
            let text = try Self.dump(chain)
            #expect(text.contains("acc = \(type).xor acc,"), "no chaining form for \(type)\n\(text)")
        }
    }
}

extension UInt32 {
    /// `i32.rotr` on the raw representation, for the expectations above.
    fileprivate func rotated(_ amount: UInt32) -> UInt32 {
        let s = amount % 32
        return (self >> s) | (self << (32 - s))
    }
}
