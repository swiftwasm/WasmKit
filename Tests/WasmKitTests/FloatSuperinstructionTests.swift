import Testing
import WAT

@_spi(OnlyForCLI) @testable import WasmKit

/// Tests for the two-operation float superinstructions
/// (`f{32,64}{Add,Sub,Mul}{Add,Sub,Mul}`), which keep the intermediate of
/// `(a op1 b) op2 c` in a register instead of a frame slot.
///
/// The two properties that matter:
///
/// 1. **No contraction.** Wasm requires each operation to round separately, so
///    `f64MulAdd` must be `fmul` followed by `fadd`, never `fmadd`. The value
///    sets below include triples where the two differ in the last bit.
/// 2. **The translator only folds a dead intermediate**, and folds both operand
///    positions (subject to the commutativity restriction on the right-hand
///    position when `op2` is `sub`).
@Suite
struct FloatSuperinstructionTests {

    enum BinOp: String, CaseIterable {
        case add, sub, mul

        func apply<T: BinaryFloatingPoint>(_ a: T, _ b: T) -> T {
            switch self {
            case .add: return a + b
            case .sub: return a - b
            case .mul: return a * b
            }
        }
        var isCommutative: Bool { self != .sub }
    }

    /// How the superinstruction prints in an `explore` dump, e.g. `f64.mul.add`.
    static func opcodeName(_ type: String, _ op1: BinOp, _ op2: BinOp) -> String {
        "\(type).\(op1.rawValue).\(op2.rawValue)"
    }

    static func dump(_ wat: String) throws -> String {
        try FusedCompareBranchTests.dump(wat)
    }
    static func withInstances(_ wat: String, _ body: (Instance) throws -> Void) throws {
        try FusedCompareBranchTests.withInstances(wat, body)
    }

    /// Triples chosen so that `fmadd(a, b, c)` and `fadd(fmul(a, b), c)` give
    /// different answers, plus the usual specials.
    ///
    /// `a = 1 + 2^-52`, `b = 1 - 2^-52`, `c = -1`: the exact product is
    /// `1 - 2^-104`, which rounds to `1.0` in double precision, so the
    /// uncontracted result is exactly `0`; a fused multiply-add keeps the extra
    /// bits and returns `-2^-104`. `f32` gets the same construction at
    /// `2^-23`/`2^-46`.
    static let f64Triples: [(Float64, Float64, Float64)] = {
        let eps = Float64(bitPattern: 0x3CB0_0000_0000_0000)  // 2^-52
        var triples: [(Float64, Float64, Float64)] = [
            (1 + eps, 1 - eps, -1),
            (1 - eps, 1 + eps, -1),
            (1 + eps, 1 + eps, -1),
            // Same idea one binade up, and with the operands' roles exchanged.
            (2 + 2 * eps, 1 - eps, -2),
            (1e300, 1e300, -Float64.infinity),
        ]
        let specials: [Float64] = [
            0, -0.0, 1, -1, 3, 0.1, .infinity, -.infinity, .nan,
            Float64(bitPattern: 1),  // smallest denormal
            .greatestFiniteMagnitude, .leastNormalMagnitude,
        ]
        for a in specials {
            for b in specials {
                triples.append((a, b, 1))
                triples.append((a, 1, b))
            }
        }
        return triples
    }()

    static let f32Triples: [(Float32, Float32, Float32)] = {
        let eps = Float32(bitPattern: 0x3400_0000)  // 2^-23
        var triples: [(Float32, Float32, Float32)] = [
            (1 + eps, 1 - eps, -1),
            (1 - eps, 1 + eps, -1),
            (1 + eps, 1 + eps, -1),
            (2 + 2 * eps, 1 - eps, -2),
            (1e38, 1e38, -Float32.infinity),
        ]
        let specials: [Float32] = [
            0, -0.0, 1, -1, 3, 0.1, .infinity, -.infinity, .nan,
            Float32(bitPattern: 1),
            .greatestFiniteMagnitude, .leastNormalMagnitude,
        ]
        for a in specials {
            for b in specials {
                triples.append((a, b, 1))
                triples.append((a, 1, b))
            }
        }
        return triples
    }()

    /// `(a op1 b) op2 c` with the intermediate as the **left** operand of the
    /// second operation, plus a reference function that keeps the intermediate
    /// in a local so the translator cannot fold it.
    static func leftModule(_ type: String, _ op1: BinOp, _ op2: BinOp) -> String {
        """
        (module
            (func (export "fused") (param $a \(type)) (param $b \(type)) (param $c \(type)) (result \(type))
                (\(type).\(op2.rawValue)
                    (\(type).\(op1.rawValue) (local.get $a) (local.get $b))
                    (local.get $c))
            )
            ;; The intermediate is stored into a local, so it is live past the
            ;; consumer and the fold must not happen. This is the reference the
            ;; fused form is compared against.
            (func (export "reference") (param $a \(type)) (param $b \(type)) (param $c \(type)) (result \(type))
                (local $t \(type))
                (local.set $t (\(type).\(op1.rawValue) (local.get $a) (local.get $b)))
                (\(type).\(op2.rawValue) (local.get $t) (local.get $c))
            )
        )
        """
    }

    /// The same with the intermediate as the **right** operand.
    static func rightModule(_ type: String, _ op1: BinOp, _ op2: BinOp) -> String {
        """
        (module
            (func (export "fused") (param $a \(type)) (param $b \(type)) (param $c \(type)) (result \(type))
                (\(type).\(op2.rawValue)
                    (local.get $c)
                    (\(type).\(op1.rawValue) (local.get $a) (local.get $b)))
            )
            (func (export "reference") (param $a \(type)) (param $b \(type)) (param $c \(type)) (result \(type))
                (local $t \(type))
                (local.set $t (\(type).\(op1.rawValue) (local.get $a) (local.get $b)))
                (\(type).\(op2.rawValue) (local.get $c) (local.get $t))
            )
        )
        """
    }

    private static func check<T: BinaryFloatingPoint>(
        _ type: String, _ op1: BinOp, _ op2: BinOp,
        wat: String, intermediateOnRight: Bool,
        triples: [(T, T, T)], makeValue: (T) -> Value, readValue: (Value) -> T
    ) throws {
        let text = try dump(wat)
        // Fusion happens for the left position always, and for the right
        // position only when `op2` commutes.
        let shouldFuse = !intermediateOnRight || op2.isCommutative
        let opcode = opcodeName(type, op1, op2)
        if shouldFuse {
            #expect(text.contains(opcode + " "), "not fused (\(opcode)): \(text)")
        } else {
            #expect(!text.contains(opcode + " "), "unexpectedly fused (\(opcode)): \(text)")
        }
        // The `reference` function must keep both plain instructions either way.
        #expect(
            text.components(separatedBy: opcode + " ").count - 1 == (shouldFuse ? 1 : 0),
            "reference function was folded too: \(text)")

        try withInstances(wat) { instance in
            let fused = try #require(instance.exports[function: "fused"])
            let reference = try #require(instance.exports[function: "reference"])
            for (a, b, c) in triples {
                let args = [makeValue(a), makeValue(b), makeValue(c)]
                let got = readValue(try fused(args)[0])
                let ref = readValue(try reference(args)[0])
                // Two IEEE operations, each rounded: exactly what the
                // uncompiled pair computes, bit for bit (NaN payloads
                // included, since neither side canonicalises).
                let expected: T =
                    intermediateOnRight
                    ? op2.apply(c, op1.apply(a, b))
                    : op2.apply(op1.apply(a, b), c)
                let label = "\(type) (\(a) \(op1.rawValue) \(b)) \(op2.rawValue) \(c)"
                if expected.isNaN {
                    #expect(got.isNaN, "fused \(label)")
                    #expect(ref.isNaN, "reference \(label)")
                } else {
                    #expect(got == expected, "fused \(label): got \(got)")
                    #expect(ref == expected, "reference \(label): got \(ref)")
                    // Signed zero is not distinguished by `==`.
                    #expect(got.sign == expected.sign, "fused sign \(label)")
                }
            }
        }
    }

    @Test(arguments: BinOp.allCases, BinOp.allCases)
    func f64IntermediateOnLeft(_ op1: BinOp, _ op2: BinOp) throws {
        try Self.check(
            "f64", op1, op2, wat: Self.leftModule("f64", op1, op2), intermediateOnRight: false,
            triples: Self.f64Triples, makeValue: { .f64($0.bitPattern) },
            readValue: { Float64(bitPattern: $0.f64) })
    }

    @Test(arguments: BinOp.allCases, BinOp.allCases)
    func f64IntermediateOnRight(_ op1: BinOp, _ op2: BinOp) throws {
        try Self.check(
            "f64", op1, op2, wat: Self.rightModule("f64", op1, op2), intermediateOnRight: true,
            triples: Self.f64Triples, makeValue: { .f64($0.bitPattern) },
            readValue: { Float64(bitPattern: $0.f64) })
    }

    @Test(arguments: BinOp.allCases, BinOp.allCases)
    func f32IntermediateOnLeft(_ op1: BinOp, _ op2: BinOp) throws {
        try Self.check(
            "f32", op1, op2, wat: Self.leftModule("f32", op1, op2), intermediateOnRight: false,
            triples: Self.f32Triples, makeValue: { .f32($0.bitPattern) },
            readValue: { Float32(bitPattern: $0.f32) })
    }

    @Test(arguments: BinOp.allCases, BinOp.allCases)
    func f32IntermediateOnRight(_ op1: BinOp, _ op2: BinOp) throws {
        try Self.check(
            "f32", op1, op2, wat: Self.rightModule("f32", op1, op2), intermediateOnRight: true,
            triples: Self.f32Triples, makeValue: { .f32($0.bitPattern) },
            readValue: { Float32(bitPattern: $0.f32) })
    }

    /// The exact case that separates `fmul; fadd` from `fmadd`, spelled out so
    /// a regression names itself.
    @Test
    func doesNotContractIntoAFusedMultiplyAdd() throws {
        let wat = Self.leftModule("f64", .mul, .add)
        #expect(try Self.dump(wat).contains("f64.mul.add "))
        let eps = Float64(bitPattern: 0x3CB0_0000_0000_0000)  // 2^-52
        let a = 1 + eps, b = 1 - eps, c = -1.0
        // fmul(a, b) rounds 1 - 2^-104 to 1.0, so the sum is exactly zero.
        // `a.addingProduct` (a real FMA) gives -2^-104 instead.
        #expect(a * b + c == 0)
        #expect(c.addingProduct(a, b) != 0)
        try Self.withInstances(wat) { instance in
            let fused = try #require(instance.exports[function: "fused"])
            let out = try fused([.f64(a.bitPattern), .f64(b.bitPattern), .f64(c.bitPattern)])
            #expect(Float64(bitPattern: out[0].f64) == 0, "contracted into an fma: \(out)")
        }
    }

    /// A float operation whose result is stored into a local before being used
    /// is not a dead intermediate; the pair must stay unfused. (`local.set`
    /// relinks the producer's result, so this also checks that relinking and
    /// the fold do not both fire.)
    @Test
    func liveIntermediateIsNotFused() throws {
        let text = try Self.dump(
            """
            (module
                (func (export "f") (param $a f64) (param $b f64) (param $c f64) (result f64)
                    (local $t f64)
                    (local.set $t (f64.mul (local.get $a) (local.get $b)))
                    (f64.add (f64.add (local.get $t) (local.get $c)) (local.get $t))
                )
            )
            """)
        #expect(!text.contains("f64.mul.add "), "live intermediate was folded: \(text)")
    }

    /// A label between the two operations means control can arrive at the
    /// second one without having run the first, so the rewind must be refused.
    @Test
    func blockBoundaryBetweenTheTwoOperationsBlocksTheFold() throws {
        let wat = """
            (module
                (func (export "f") (param $a f64) (param $b f64) (param $c f64) (result f64)
                    (f64.add
                        (block (result f64)
                            (f64.mul (local.get $a) (local.get $b))
                        )
                        (local.get $c))
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(!text.contains("f64.mul.add "), "folded across a label: \(text)")
        try Self.withInstances(wat) { instance in
            let f = try #require(instance.exports[function: "f"])
            let out = try f([.f64(Float64(3).bitPattern), .f64(Float64(4).bitPattern), .f64(Float64(5).bitPattern)])
            #expect(Float64(bitPattern: out[0].f64) == 17)
        }
    }

    /// Three operations in a row fold pairwise: the first two become one
    /// superinstruction, whose result is a real slot again, and the third stays
    /// a plain binary operation.
    @Test
    func chainOfThreeFoldsTheFirstPairOnly() throws {
        let wat = """
            (module
                (func (export "f") (param $a f64) (param $b f64) (param $c f64) (param $d f64) (result f64)
                    (f64.mul
                        (f64.add (f64.mul (local.get $a) (local.get $b)) (local.get $c))
                        (local.get $d))
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("f64.mul.add "), "first pair not folded: \(text)")
        // The third operation consumes the pair's result, which issue 012
        // stage 2 hands over in `freg` instead of a frame slot, so the
        // superinstruction is the accumulator-producing form and the `f64.mul`
        // reads `facc`.
        #expect(text.contains("facc = f64.mul.add "), "pair did not produce into the accumulator: \(text)")
        #expect(text.contains("= f64.mul facc,"), "third operation disappeared: \(text)")
        try Self.withInstances(wat) { instance in
            let f = try #require(instance.exports[function: "f"])
            let out = try f([
                .f64(Float64(3).bitPattern), .f64(Float64(4).bitPattern),
                .f64(Float64(5).bitPattern), .f64(Float64(2).bitPattern),
            ])
            #expect(Float64(bitPattern: out[0].f64) == 34)
        }
    }

    /// A `f64.div` producer has no superinstruction, so nothing is folded and
    /// the pair still computes the right answer.
    @Test
    func divisionIsNotFused() throws {
        let wat = """
            (module
                (func (export "f") (param $a f64) (param $b f64) (param $c f64) (result f64)
                    (f64.add (f64.div (local.get $a) (local.get $b)) (local.get $c))
                )
            )
            """
        let text = try Self.dump(wat)
        // No superinstruction pairs with `div`, but the accumulator does: the
        // quotient is a dead temporary the `f64.add` pops immediately, so it
        // travels in `freg` (issue 012 stage 2).
        #expect(text.contains("facc = f64.div "), "division disappeared: \(text)")
        #expect(text.contains("= f64.add facc,"), "the add did not read the accumulator: \(text)")
        try Self.withInstances(wat) { instance in
            let f = try #require(instance.exports[function: "f"])
            let out = try f([.f64(Float64(6).bitPattern), .f64(Float64(4).bitPattern), .f64(Float64(1).bitPattern)])
            #expect(Float64(bitPattern: out[0].f64) == 2.5)
        }
    }
}
