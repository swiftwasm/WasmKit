import Testing
import WAT

@_spi(OnlyForCLI) @testable import WasmKit

/// Tests for the two-operation integer superinstructions (`i32ShlAdd`,
/// `i64XorRotl`, ... and the reversed `i32MulSubRev`), which keep the
/// intermediate of `(a op1 b) op2 c` in a register instead of a frame slot.
///
/// What has to hold:
///
/// 1. **Exact semantics.** Every operation is wrapping (`&+`/`&-`/`&*`) or a
///    bit operation, and the shifts and rotates mask their amount modulo the
///    width. The value set therefore contains `0`, `1`, `-1`, `min`, `max` and
///    shift amounts at, just below and far above the width.
/// 2. **The translator folds only a dead intermediate**, and folds every
///    operand position the ISA has an opcode for: the left one always, the
///    right one by swapping when `op2` commutes, and the right one via a
///    reversed opcode for `i32.mul -> i32.sub`.
@Suite
struct IntegerSuperinstructionTests {

    // MARK: - The operation model

    enum IntOp: String, CaseIterable {
        case add, sub, mul, and, or, xor, shl
        case shrU = "shr_u"
        case rotl

        /// The Wasm spelling, e.g. `shr_u`.
        var wat: String { rawValue }
        /// The spelling the disassembler uses inside an opcode name.
        var printed: String { rawValue }

        var isCommutative: Bool {
            switch self {
            case .add, .mul, .and, .or, .xor: return true
            case .sub, .shl, .shrU, .rotl: return false
            }
        }

        /// The reference implementation, on the raw unsigned representation of
        /// the operand type. Deliberately written out here rather than reusing
        /// WasmKit's own helpers, so a change to those cannot make the test
        /// agree with a bug.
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
            case .rotl:
                let s = b % width
                // Swift's `<<`/`>>` on unsigned values are the "smart" shifts:
                // an over-shift yields 0, which is what makes the `s == 0` case
                // (`a >> bitWidth`) come out right.
                return (a << s) | (a >> (width - s))
            }
        }
    }

    /// One superinstruction in the ISA: `result = (x op1 y) op2 z`, or
    /// `result = z op2 (x op1 y)` when ``reversed``.
    struct Pair: CustomStringConvertible {
        let type: String
        let op1: IntOp
        let op2: IntOp
        var reversed: Bool = false

        /// How the disassembler prints it.
        var opcode: String {
            reversed ? "\(type).\(op2.printed).\(op1.printed)" : "\(type).\(op1.printed).\(op2.printed)"
        }
        var description: String { (reversed ? "rev " : "") + "\(type).\(op1.wat)>\(op2.wat)" }
    }

    /// Exactly the list in `Instruction.intBinBinOps`. Kept spelled out (rather
    /// than derived) so that dropping an opcode from the ISA fails a test
    /// instead of silently shrinking the matrix.
    static let pairs: [Pair] = {
        let i32Pairs: [(IntOp, IntOp)] = [
            (.shl, .add), (.mul, .add), (.add, .add), (.and, .add),
            (.shrU, .and), (.or, .and), (.shrU, .add), (.sub, .and),
            (.shl, .or), (.add, .and), (.shrU, .or), (.xor, .shrU),
            (.add, .sub), (.xor, .shl), (.sub, .add), (.and, .shl),
        ]
        let i64Pairs: [(IntOp, IntOp)] = [
            (.xor, .rotl), (.mul, .add), (.shl, .and), (.and, .mul),
            (.shl, .or), (.xor, .and), (.mul, .xor), (.and, .xor),
            (.rotl, .xor), (.sub, .and), (.xor, .xor), (.or, .or),
            (.shrU, .and), (.and, .and), (.xor, .mul), (.xor, .shrU),
        ]
        return i32Pairs.map { Pair(type: "i32", op1: $0.0, op2: $0.1) }
            + i64Pairs.map { Pair(type: "i64", op1: $0.0, op2: $0.1) }
            + [Pair(type: "i32", op1: .mul, op2: .sub, reversed: true)]
    }()

    /// Whether the ISA can fuse `pair` with the intermediate in the given
    /// operand position of the consumer.
    static func fuses(_ pair: Pair, intermediateOnRight: Bool) -> Bool {
        if !intermediateOnRight { return !pair.reversed }
        // The right position is reached either by swapping a commutative `op2`
        // into the forward encoding, or by a dedicated reversed opcode.
        return pair.reversed || pair.op2.isCommutative
    }

    // MARK: - Values

    /// Boundary values: zero, one, all-ones (`-1`), the signed extremes, a
    /// couple of bit patterns that are not symmetric, and shift amounts at,
    /// just below and far above the width (`31`, `32`, `64`, `255`) so the
    /// masking of a shift/rotate amount is exercised in both operand roles.
    static let i32Values: [UInt32] = [
        0, 1, 0xFFFF_FFFF, 0x8000_0000, 0x7FFF_FFFF, 31, 32, 0xDEAD_BEEF,
    ]
    static let i64Values: [UInt64] = [
        0, 1, 0xFFFF_FFFF_FFFF_FFFF, 0x8000_0000_0000_0000, 0x7FFF_FFFF_FFFF_FFFF,
        63, 64, 0xDEAD_BEEF_CAFE_F00D,
    ]
    /// Extra triples aimed squarely at shift and rotate amounts, including
    /// amounts far past the width and "negative" ones.
    static let i32Extra: [(UInt32, UInt32, UInt32)] = [
        (0xDEAD_BEEF, 33, 1), (0xDEAD_BEEF, 63, 1), (0xDEAD_BEEF, 255, 1),
        (0xDEAD_BEEF, 0xFFFF_FFFF, 1), (1, 32, 0xDEAD_BEEF), (1, 0, 0xDEAD_BEEF),
        (0x8000_0000, 1, 0x8000_0000), (0xFFFF_FFFF, 0xFFFF_FFFF, 0xFFFF_FFFF),
    ]
    static let i64Extra: [(UInt64, UInt64, UInt64)] = [
        (0xDEAD_BEEF_CAFE_F00D, 65, 1), (0xDEAD_BEEF_CAFE_F00D, 127, 1),
        (0xDEAD_BEEF_CAFE_F00D, 255, 1), (0xDEAD_BEEF_CAFE_F00D, 0xFFFF_FFFF_FFFF_FFFF, 1),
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

    // MARK: - Modules

    static func dump(_ wat: String) throws -> String {
        try FusedCompareBranchTests.dump(wat)
    }
    static func withInstances(_ wat: String, _ body: (Instance) throws -> Void) throws {
        try FusedCompareBranchTests.withInstances(wat, body)
    }

    /// `fused` puts the two operations adjacent so the translator folds them;
    /// `reference` stores the intermediate into a local, which keeps both plain
    /// instructions and is what the fused function is compared against.
    static func module(_ pair: Pair, intermediateOnRight: Bool) -> String {
        let t = pair.type
        let (o1, o2) = (pair.op1.wat, pair.op2.wat)
        func consumer(_ intermediate: String) -> String {
            intermediateOnRight
                ? "(\(t).\(o2) (local.get $c) \(intermediate))"
                : "(\(t).\(o2) \(intermediate) (local.get $c))"
        }
        return """
            (module
                (func (export "fused") (param $a \(t)) (param $b \(t)) (param $c \(t)) (result \(t))
                    \(consumer("(\(t).\(o1) (local.get $a) (local.get $b))"))
                )
                (func (export "reference") (param $a \(t)) (param $b \(t)) (param $c \(t)) (result \(t))
                    (local $t \(t))
                    (local.set $t (\(t).\(o1) (local.get $a) (local.get $b)))
                    \(consumer("(local.get $t)"))
                )
            )
            """
    }

    // MARK: - The matrix

    private static func check<T: FixedWidthInteger & UnsignedInteger>(
        _ pair: Pair, intermediateOnRight: Bool, triples: [(T, T, T)],
        makeValue: (T) -> Value, readValue: (Value) -> T
    ) throws {
        let wat = module(pair, intermediateOnRight: intermediateOnRight)
        let text = try dump(wat)
        let shouldFuse = fuses(pair, intermediateOnRight: intermediateOnRight)
        let opcode = pair.opcode + " "
        let occurrences = text.components(separatedBy: opcode).count - 1
        // Exactly the `fused` function folds, and only when the ISA has the
        // shape; the `reference` function must keep the plain pair either way.
        #expect(
            occurrences == (shouldFuse ? 1 : 0),
            "\(pair) right=\(intermediateOnRight): expected \(shouldFuse ? 1 : 0) \(pair.opcode), got \(occurrences)\n\(text)"
        )

        try withInstances(wat) { instance in
            let fused = try #require(instance.exports[function: "fused"])
            let reference = try #require(instance.exports[function: "reference"])
            var firstFailure: String?
            for (a, b, c) in triples {
                let args = [makeValue(a), makeValue(b), makeValue(c)]
                let intermediate = pair.op1.apply(a, b)
                let expected =
                    intermediateOnRight
                    ? pair.op2.apply(c, intermediate)
                    : pair.op2.apply(intermediate, c)
                let got = readValue(try fused(args)[0])
                let ref = readValue(try reference(args)[0])
                if got != expected || ref != expected {
                    firstFailure =
                        "\(pair) right=\(intermediateOnRight) a=\(a) b=\(b) c=\(c): "
                        + "fused \(got), reference \(ref), expected \(expected)"
                    break
                }
            }
            #expect(firstFailure == nil, "\(firstFailure ?? "")")
        }
    }

    @Test(arguments: IntegerSuperinstructionTests.pairs, [false, true])
    func superinstructionMatchesTheUnfusedPair(_ pair: Pair, _ intermediateOnRight: Bool) throws {
        if pair.type == "i32" {
            try Self.check(
                pair, intermediateOnRight: intermediateOnRight,
                triples: Self.triples(Self.i32Values, Self.i32Extra),
                makeValue: { .i32($0) }, readValue: { $0.i32 })
        } else {
            try Self.check(
                pair, intermediateOnRight: intermediateOnRight,
                triples: Self.triples(Self.i64Values, Self.i64Extra),
                makeValue: { .i64($0) }, readValue: { $0.i64 })
        }
    }

    // MARK: - When the fold must not happen

    /// An intermediate that is read twice is not dead, so folding it would drop
    /// a value someone still reads. (`local.set` relinks the producer's result
    /// slot; this also checks that relinking and the fold do not both fire.)
    @Test
    func liveIntermediateIsNotFused() throws {
        let wat = """
            (module
                (func (export "f") (param $a i32) (param $b i32) (param $c i32) (result i32)
                    (local $t i32)
                    (local.set $t (i32.shl (local.get $a) (local.get $b)))
                    (i32.add (i32.add (local.get $t) (local.get $c)) (local.get $t))
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(!text.contains("i32.shl.add "), "live intermediate was folded: \(text)")
        try Self.withInstances(wat) { instance in
            let f = try #require(instance.exports[function: "f"])
            // (3 << 2) + 5 + (3 << 2) = 12 + 5 + 12
            #expect(try f([.i32(3), .i32(2), .i32(5)])[0].i32 == 29)
        }
    }

    /// A label between the two operations means control can arrive at the
    /// consumer without having run the producer, so the rewind must be refused.
    @Test
    func blockBoundaryBetweenTheTwoOperationsBlocksTheFold() throws {
        let wat = """
            (module
                (func (export "f") (param $a i32) (param $b i32) (param $c i32) (result i32)
                    (i32.add
                        (block (result i32)
                            (i32.shl (local.get $a) (local.get $b))
                        )
                        (local.get $c))
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(!text.contains("i32.shl.add "), "folded across a label: \(text)")
        try Self.withInstances(wat) { instance in
            let f = try #require(instance.exports[function: "f"])
            #expect(try f([.i32(3), .i32(2), .i32(5)])[0].i32 == 17)
        }
    }

    /// The same for a branch target reached from inside the block: the label is
    /// pinned between producer and consumer, so `canRewind` refuses.
    @Test
    func branchTargetBetweenTheTwoOperationsBlocksTheFold() throws {
        let wat = """
            (module
                (func (export "f") (param $a i32) (param $b i32) (param $c i32) (result i32)
                    (i32.add
                        (block (result i32)
                            (i32.shl (local.get $a) (local.get $b))
                            (br_if 0 (local.get $c))
                            (drop)
                            (i32.const 7)
                        )
                        (local.get $c))
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(!text.contains("i32.shl.add "), "folded across a pinned label: \(text)")
        try Self.withInstances(wat) { instance in
            let f = try #require(instance.exports[function: "f"])
            #expect(try f([.i32(3), .i32(2), .i32(5)])[0].i32 == 17)  // br taken: 12 + 5
            #expect(try f([.i32(3), .i32(2), .i32(0)])[0].i32 == 7)  // fell through: 7 + 0
        }
    }

    /// `i32.div_u` can trap and therefore has no superinstruction; the pair
    /// stays unfused and still computes the right answer.
    @Test
    func divisionIsNotFused() throws {
        let wat = """
            (module
                (func (export "f") (param $a i32) (param $b i32) (param $c i32) (result i32)
                    (i32.add (i32.div_u (local.get $a) (local.get $b)) (local.get $c))
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("i32DivU("), "division disappeared: \(text)")
        try Self.withInstances(wat) { instance in
            let f = try #require(instance.exports[function: "f"])
            #expect(try f([.i32(9), .i32(4), .i32(1)])[0].i32 == 3)
        }
    }

    /// A pair the ISA does not carry (`i32.rotl -> i32.add`) must fall back to
    /// the two plain instructions rather than silently pick another opcode.
    @Test
    func aPairWithoutAnOpcodeIsNotFused() throws {
        let wat = """
            (module
                (func (export "f") (param $a i32) (param $b i32) (param $c i32) (result i32)
                    (i32.add (i32.rotl (local.get $a) (local.get $b)) (local.get $c))
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("= i32.rotl "), "rotate disappeared: \(text)")
        #expect(text.contains("= i32.add "), "add disappeared: \(text)")
        try Self.withInstances(wat) { instance in
            let f = try #require(instance.exports[function: "f"])
            // rotl(0x8000_0001, 1) == 0x0000_0003, plus 1.
            #expect(try f([.i32(0x8000_0001), .i32(1), .i32(1)])[0].i32 == 4)
        }
    }

    // MARK: - Chains

    /// Three operations in a row fold pairwise: the first two become one
    /// superinstruction, whose result is a real slot again, so the third stays a
    /// plain binary operation. (A superinstruction records no fusion candidate,
    /// which is what keeps the ISA at pairs.)
    @Test
    func chainOfThreeFoldsTheFirstPairOnly() throws {
        let wat = """
            (module
                (func (export "f") (param $a i32) (param $b i32) (param $c i32) (param $d i32) (result i32)
                    (i32.add
                        (i32.add (i32.shl (local.get $a) (local.get $b)) (local.get $c))
                        (local.get $d))
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("i32.shl.add "), "first pair not folded: \(text)")
        #expect(text.contains("= i32.add "), "third operation disappeared: \(text)")
        #expect(!text.contains("i32.add.add "), "three operations folded into one: \(text)")
        try Self.withInstances(wat) { instance in
            let f = try #require(instance.exports[function: "f"])
            // ((3 << 2) + 5) + 7
            #expect(try f([.i32(3), .i32(2), .i32(5), .i32(7)])[0].i32 == 24)
        }
    }

    /// The i64 keccak shape: `xor` feeding `and` feeding `xor` collapses to
    /// `i64.xor.and` plus a plain `i64.xor`, and computes `w ^ (y & ~x)`.
    @Test
    func keccakChiStepFoldsToOneSuperinstructionPlusOneOp() throws {
        let wat = """
            (module
                (func (export "f") (param $x i64) (param $y i64) (param $w i64) (result i64)
                    (i64.xor
                        (local.get $w)
                        (i64.and
                            (local.get $y)
                            (i64.xor (local.get $x) (i64.const -1))))
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("i64.xor.and "), "chi step not folded: \(text)")
        try Self.withInstances(wat) { instance in
            let f = try #require(instance.exports[function: "f"])
            for (x, y, w) in Self.triples(Self.i64Values, Self.i64Extra).prefix(200) {
                let expected = w ^ (y & ~x)
                #expect(try f([.i64(x), .i64(y), .i64(w)])[0].i64 == expected)
            }
        }
    }

    // MARK: - ISA coverage

    /// Every opcode in the family is reachable from some Wasm the translator
    /// can see, in at least one operand position.
    @Test
    func everySuperinstructionIsReachable() throws {
        for pair in Self.pairs {
            let onRight = pair.reversed
            let text = try Self.dump(Self.module(pair, intermediateOnRight: onRight))
            #expect(text.contains(pair.opcode + " "), "\(pair) never emitted:\n\(text)")
        }
    }
}
