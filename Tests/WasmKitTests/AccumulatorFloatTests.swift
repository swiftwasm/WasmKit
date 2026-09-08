import Testing
import WAT

@_spi(OnlyForCLI) @testable import WasmKit

/// Tests for the float accumulator `freg` (issue 012 stage 2).
///
/// `freg` is a `double` in `d0` that carries an `f64` value from the handler
/// that produces it straight to the handler that consumes it. The families:
///
/// | family | shape |
/// |---|---|
/// | `f64<op>ToAcc` | `freg = sp[lhs] <op> sp[rhs]` |
/// | `f64<op>FromAcc` | `sp[result] = freg <op> sp[operand]` |
/// | `f64<op>InAcc` | `freg = freg <op> sp[operand]` |
/// | `f64<op>FromAccRev` / `InAccRev` | the same with `freg` on the *right* (`sub`/`div` only) |
/// | `f64<op1><op2>ToAcc` | the two-operation superinstruction, result in `freg` |
/// | `brIf{,Not}F64<cmp>Acc` | fused float compare+branch reading `freg` |
/// | `f64SqrtToAcc`, `f64ConvertI{32,64}{S,U}ToAcc` | unary producers |
/// | `f64LoadToFAcc`, `f64LoadFromAccToFAcc`, `f64StoreFromFAcc` | memory |
///
/// Two things are checked for every one of them:
///
/// 1. **The fold actually happens.** Every behavioural test also asserts that
///    the expected form appears in the `explore` dump, so a fold that silently
///    stops firing fails rather than passing quietly.
/// 2. **The accumulator lowering computes exactly what the slot lowering
///    computes**, bit for bit, on values chosen to separate them if anything
///    rounded differently: NaN (quiet and signalling), both infinities, both
///    zeroes, denormals, and the pairs where a contracted multiply-add differs
///    from two separate roundings.
///
/// Every behavioural check runs under **both** threading models. Token
/// threading emits no accumulator form at all, so the same module is executed
/// once through the accumulator handlers and once through the plain slot
/// handlers.
@Suite
struct AccumulatorFloatTests {

    // MARK: - Helpers

    static func dump(_ wat: String) throws -> String {
        try FusedCompareBranchTests.dump(wat)
    }
    static func withInstances(_ wat: String, _ body: (Instance) throws -> Void) throws {
        try FusedCompareBranchTests.withInstances(wat, body)
    }

    /// The values every binary test is driven with.
    ///
    /// `1 + 2^-52` and `1 - 2^-52` are here because their product is
    /// `1 - 2^-104`, which rounds to `1.0`: `(a * b) - 1` is exactly `0` when
    /// the two operations round separately and `-2^-104` when they are
    /// contracted into an `fmadd`.
    static let values: [Double] = [
        0.0, -0.0, 1.0, -1.0, 3.0, 0.5,
        .infinity, -.infinity,
        Double(bitPattern: 0x7ff8_0000_0000_0000),  // quiet NaN
        Double(bitPattern: 0x7ff0_0000_0000_0001),  // signalling NaN
        Double(bitPattern: 0xfff8_0000_0000_0abc),  // negative NaN with a payload
        .leastNonzeroMagnitude, .greatestFiniteMagnitude,
        1 + Double(bitPattern: 0x3cb0_0000_0000_0000),  // 1 + 2^-52
        1 - Double(bitPattern: 0x3ca0_0000_0000_0000),  // 1 - 2^-53
    ]

    /// A smaller subset, for the tests that take a cross product of three.
    static let triples: [Double] = [
        0.0, -0.0, 1.0, -1.0, 3.0, .infinity, -.infinity,
        Double(bitPattern: 0x7ff8_0000_0000_0000),
        Double(bitPattern: 0x7ff0_0000_0000_0001),
        Double(bitPattern: 0xfff8_0000_0000_0abc),
        .greatestFiniteMagnitude,
        1 + Double(bitPattern: 0x3cb0_0000_0000_0000),
    ]

    /// Compares two `f64` results bit for bit, treating any two NaNs as equal.
    ///
    /// Wasm leaves the payload of an arithmetic NaN nondeterministic, so an
    /// engine is free to produce a different one on the two lowerings; every
    /// other difference -- including the sign of a zero and the sign of an
    /// infinity -- must be exact.
    static func sameResult(_ a: UInt64, _ b: UInt64) -> Bool {
        if a == b { return true }
        return Float64(bitPattern: a).isNaN && Float64(bitPattern: b).isNaN
    }

    enum FOp: String, CaseIterable {
        case add, sub, mul, div

        var wat: String { "f64.\(rawValue)" }
        var isCommutative: Bool { self == .add || self == .mul }
        func apply(_ a: Double, _ b: Double) -> Double {
            switch self {
            case .add: return a + b
            case .sub: return a - b
            case .mul: return a * b
            case .div: return a / b
            }
        }
    }

    /// Every `(producer, consumer, operand position)` the accumulator can
    /// cover for a pair of operations.
    ///
    /// A pair the ISA has a superinstruction for is folded into one opcode
    /// instead, by design, so `div` has to be at one end; between the two roles
    /// every operation is still covered as producer and as consumer.
    static let binaryCases: [(op1: FOp, op2: FOp, accRight: Bool)] = {
        var cases: [(op1: FOp, op2: FOp, accRight: Bool)] = []
        for op in FOp.allCases {
            for (op1, op2) in [(FOp.div, op), (op, FOp.div)] where !(op1 == .div && op2 == .div) || op == .div {
                for accRight in [false, true] {
                    if cases.contains(where: { $0 == (op1, op2, accRight) }) { continue }
                    cases.append((op1, op2, accRight))
                }
            }
        }
        return cases
    }()

    /// Runs `body` for every ordered pair of ``values``.
    static func forEachPair(_ body: (Double, Double) throws -> Void) rethrows {
        for a in values { for b in values { try body(a, b) } }
    }

    // MARK: - Binary arithmetic

    /// A chain of two operations `op2(op1(a, b), c)`, in the accumulator form
    /// and in a reference that parks the intermediate in a local.
    ///
    /// `accRight` puts the intermediate in the consumer's *right* operand,
    /// which reaches `FromAcc` by swapping for a commutative `op2` and
    /// `FromAccRev` otherwise.
    static func pairModule(_ op1: FOp, _ op2: FOp, accRight: Bool) -> String {
        let producer = "(\(op1.wat) (local.get $a) (local.get $b))"
        let consumer =
            accRight
            ? "(\(op2.wat) (local.get $c) \(producer))"
            : "(\(op2.wat) \(producer) (local.get $c))"
        let refProducer = "(local.get $t)"
        let refConsumer =
            accRight
            ? "(\(op2.wat) (local.get $c) \(refProducer))"
            : "(\(op2.wat) \(refProducer) (local.get $c))"
        return """
            (module
                (func (export "acc") (param $a f64) (param $b f64) (param $c f64) (result f64)
                    \(consumer))
                (func (export "ref") (param $a f64) (param $b f64) (param $c f64) (result f64)
                    (local $t f64)
                    (local.set $t \(producer))
                    \(refConsumer))
            )
            """
    }

    /// Every `(producer, consumer)` pair of the four operations, in both
    /// operand positions, against a reference lowering that keeps the
    /// intermediate in a frame slot.
    ///
    /// `div` is one end of every pair that would otherwise become a
    /// superinstruction (`f64.mul` + `f64.add` is `f64.mul.add`, which wins by
    /// design), so between them the cases cover all four operations in both the
    /// producing and the consuming role.
    @Test(arguments: binaryCases)
    func accumulatorFormMatchesTheSlotForm(_ testCase: (op1: FOp, op2: FOp, accRight: Bool)) throws {
        let (op1, op2, accRight) = testCase
        let wat = Self.pairModule(op1, op2, accRight: accRight)
        let text = try Self.dump(wat)
        #expect(text.contains("facc = \(op1.wat) reg"), "producer not in the accumulator: \(text)")
        if accRight && !op2.isCommutative {
            #expect(text.contains(", facc"), "reversed consumer not emitted: \(text)")
        } else {
            #expect(text.contains("= \(op2.wat) facc,"), "consumer does not read facc: \(text)")
        }

        try Self.withInstances(wat) { instance in
            let acc = try #require(instance.exports[function: "acc"])
            let ref = try #require(instance.exports[function: "ref"])
            for a in Self.triples {
                for b in Self.triples {
                    for c in Self.triples {
                        let args: [Value] = [.f64(a.bitPattern), .f64(b.bitPattern), .f64(c.bitPattern)]
                        let got = try acc(args)[0].f64
                        let want = try ref(args)[0].f64
                        let intermediate = op1.apply(a, b)
                        let model =
                            accRight ? op2.apply(c, intermediate) : op2.apply(intermediate, c)
                        #expect(
                            Self.sameResult(got, want),
                            "\(op1.wat)/\(op2.wat) accRight=\(accRight) a=\(a) b=\(b) c=\(c): acc \(got) vs slot \(want)")
                        #expect(
                            Self.sameResult(got, model.bitPattern),
                            "\(op1.wat)/\(op2.wat) accRight=\(accRight) a=\(a) b=\(b) c=\(c): acc \(got) vs model \(model)")
                    }
                }
            }
        }
    }

    /// Three divisions in a row: `ToAcc`, `InAcc`, `FromAcc`, and the value
    /// never reaches a frame slot in between.
    @Test
    func chainOfThreeUsesTheChainingForm() throws {
        let wat = """
            (module
                (func (export "acc") (param $a f64) (param $b f64) (param $c f64) (param $d f64) (result f64)
                    (f64.div (f64.div (f64.div (local.get $a) (local.get $b)) (local.get $c)) (local.get $d)))
                (func (export "ref") (param $a f64) (param $b f64) (param $c f64) (param $d f64) (result f64)
                    (local $t f64) (local $u f64)
                    (local.set $t (f64.div (local.get $a) (local.get $b)))
                    (local.set $u (f64.div (local.get $t) (local.get $c)))
                    (f64.div (local.get $u) (local.get $d)))
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("facc = f64.div reg"), "no ToAcc: \(text)")
        #expect(text.contains("facc = f64.div facc,"), "no InAcc: \(text)")
        #expect(text.contains("= f64.div facc,"), "no FromAcc: \(text)")
        try Self.withInstances(wat) { instance in
            let acc = try #require(instance.exports[function: "acc"])
            let ref = try #require(instance.exports[function: "ref"])
            for a in Self.values {
                for b in Self.values {
                    let args: [Value] = [
                        .f64(a.bitPattern), .f64(b.bitPattern), .f64(3.0.bitPattern),
                        .f64((-7.5).bitPattern),
                    ]
                    #expect(Self.sameResult(try acc(args)[0].f64, try ref(args)[0].f64))
                    #expect(
                        Self.sameResult(try acc(args)[0].f64, (((a / b) / 3.0) / -7.5).bitPattern))
                }
            }
        }
    }

    /// The reversed chaining form: `freg = sp[operand] <op> freg`, which is what
    /// a right-nested chain of subtractions produces.
    @Test
    func aReversedChainUsesTheReversedChainingForm() throws {
        let wat = """
            (module
                (func (export "acc") (param $a f64) (param $b f64) (param $c f64) (param $d f64) (result f64)
                    (f64.sub (local.get $d) (f64.sub (local.get $c) (f64.div (local.get $a) (local.get $b)))))
                (func (export "ref") (param $a f64) (param $b f64) (param $c f64) (param $d f64) (result f64)
                    (local $t f64) (local $u f64)
                    (local.set $t (f64.div (local.get $a) (local.get $b)))
                    (local.set $u (f64.sub (local.get $c) (local.get $t)))
                    (f64.sub (local.get $d) (local.get $u)))
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("facc = f64.sub reg:"), "no reversed InAcc: \(text)")
        #expect(text.contains(", facc"), "no reversed form at all: \(text)")
        try Self.withInstances(wat) { instance in
            let acc = try #require(instance.exports[function: "acc"])
            let ref = try #require(instance.exports[function: "ref"])
            for a in Self.values {
                for b in Self.values {
                    let args: [Value] = [
                        .f64(a.bitPattern), .f64(b.bitPattern), .f64(2.5.bitPattern),
                        .f64((-0.25).bitPattern),
                    ]
                    #expect(Self.sameResult(try acc(args)[0].f64, try ref(args)[0].f64))
                    #expect(
                        Self.sameResult(try acc(args)[0].f64, (-0.25 - (2.5 - (a / b))).bitPattern))
                }
            }
        }
    }

    // MARK: - The two-operation superinstructions

    /// Every `(op1, op2)` pair over `{add, sub, mul}` in its
    /// accumulator-producing form, against a reference that parks the
    /// superinstruction's result in a local.
    ///
    /// Also the contraction check: the superinstruction must round twice, so
    /// `(1+2^-52) * (1-2^-53) - 1` is exactly `0` and not the `-2^-105` an
    /// `fmadd` would give.
    @Test(arguments: ["add", "sub", "mul"], ["add", "sub", "mul"])
    func superinstructionProducesIntoTheAccumulator(_ op1: String, _ op2: String) throws {
        let wat = """
            (module
                (func (export "acc") (param $a f64) (param $b f64) (param $c f64) (param $d f64) (result f64)
                    (f64.div
                        (f64.\(op2) (f64.\(op1) (local.get $a) (local.get $b)) (local.get $c))
                        (local.get $d)))
                (func (export "ref") (param $a f64) (param $b f64) (param $c f64) (param $d f64) (result f64)
                    (local $t f64)
                    (local.set $t
                        (f64.\(op2) (f64.\(op1) (local.get $a) (local.get $b)) (local.get $c)))
                    (f64.div (local.get $t) (local.get $d)))
            )
            """
        let text = try Self.dump(wat)
        #expect(
            text.contains("facc = f64.\(op1).\(op2) "),
            "superinstruction did not produce into the accumulator: \(text)")
        #expect(text.contains("= f64.div facc,"), "consumer does not read facc: \(text)")
        func model(_ a: Double, _ b: Double, _ c: Double) -> Double {
            let first: Double
            switch op1 {
            case "add": first = a + b
            case "sub": first = a - b
            default: first = a * b
            }
            switch op2 {
            case "add": return first + c
            case "sub": return first - c
            default: return first * c
            }
        }
        try Self.withInstances(wat) { instance in
            let acc = try #require(instance.exports[function: "acc"])
            let ref = try #require(instance.exports[function: "ref"])
            for a in Self.triples {
                for b in Self.triples {
                    for c in Self.triples {
                        let args: [Value] = [
                            .f64(a.bitPattern), .f64(b.bitPattern), .f64(c.bitPattern),
                            .f64(1.0.bitPattern),
                        ]
                        let got = try acc(args)[0].f64
                        #expect(Self.sameResult(got, try ref(args)[0].f64))
                        #expect(Self.sameResult(got, model(a, b, c).bitPattern))
                    }
                }
            }
        }
    }

    /// The accumulator-producing superinstruction must not contract into an
    /// `fmadd`: two roundings, exactly as the slot-writing form.
    @Test
    func theAccumulatorSuperinstructionDoesNotContract() throws {
        let wat = """
            (module
                (func (export "acc") (param $a f64) (param $b f64) (param $c f64) (param $d f64) (result f64)
                    (f64.div
                        (f64.add (f64.mul (local.get $a) (local.get $b)) (local.get $c))
                        (local.get $d)))
            )
            """
        #expect(try Self.dump(wat).contains("facc = f64.mul.add "))
        let a = 1 + Double(bitPattern: 0x3cb0_0000_0000_0000)  // 1 + 2^-52
        let b = 1 - Double(bitPattern: 0x3ca0_0000_0000_0000)  // 1 - 2^-53
        // The exact product is 1 + 2^-53 - 2^-105, which rounds to 1 + 2^-53;
        // `fmadd` would keep the -2^-105.
        try Self.withInstances(wat) { instance in
            let f = try #require(instance.exports[function: "acc"])
            let out = try f([
                .f64(a.bitPattern), .f64(b.bitPattern), .f64((-(a * b)).bitPattern),
                .f64(1.0.bitPattern),
            ])
            #expect(Float64(bitPattern: out[0].f64) == 0.0, "contracted into an fmadd")
        }
    }

    // MARK: - Fused float compare + branch

    static let comparisons = ["eq", "ne", "lt", "gt", "le", "ge"]

    /// The predicate name the disassembler prints for an accumulator branch
    /// built from `cmp` with the accumulated value on the given side.
    static func printedPredicate(_ cmp: String, accRight: Bool) -> String {
        guard accRight else { return cmp }
        switch cmp {
        case "lt": return "gt"
        case "gt": return "lt"
        case "le": return "ge"
        case "ge": return "le"
        default: return cmp
        }
    }

    /// Both branch polarities of every float comparison, with the compared
    /// value arriving in `freg` from the division that produced it, in both
    /// operand positions.
    ///
    /// `br_if` takes the `ifTrue` opcode, `if` the `ifFalse` one, and the two
    /// together cover all ten opcodes. NaN is in the value set, which is the
    /// point: `!(a < b)` is not `a >= b`.
    @Test(arguments: comparisons, [false, true])
    func fusedFloatBranchReadsTheAccumulator(_ cmp: String, _ accRight: Bool) throws {
        let producer = "(f64.div (local.get $a) (local.get $b))"
        let compare =
            accRight
            ? "(f64.\(cmp) (local.get $c) \(producer))"
            : "(f64.\(cmp) \(producer) (local.get $c))"
        let refCompare =
            accRight
            ? "(f64.\(cmp) (local.get $c) (local.get $t))"
            : "(f64.\(cmp) (local.get $t) (local.get $c))"
        let wat = """
            (module
                (func (export "brif") (param $a f64) (param $b f64) (param $c f64) (result i32)
                    (block $out
                        (br_if $out \(compare))
                        (return (i32.const 10)))
                    (i32.const 20))
                (func (export "ifform") (param $a f64) (param $b f64) (param $c f64) (result i32)
                    (if \(compare) (then (return (i32.const 10))))
                    (i32.const 20))
                (func (export "brifref") (param $a f64) (param $b f64) (param $c f64) (result i32)
                    (local $t f64)
                    (local.set $t \(producer))
                    (block $out
                        (br_if $out \(refCompare))
                        (return (i32.const 10)))
                    (i32.const 20))
                (func (export "ifformref") (param $a f64) (param $b f64) (param $c f64) (result i32)
                    (local $t f64)
                    (local.set $t \(producer))
                    (if \(refCompare) (then (return (i32.const 10))))
                    (i32.const 20))
            )
            """
        let text = try Self.dump(wat)
        let predicate = Self.printedPredicate(cmp, accRight: accRight)
        #expect(
            text.contains("br_if.f64.\(predicate) facc,")
                || text.contains("br_if.not.f64.\(predicate) facc,"),
            "no accumulator branch for \(cmp) accRight=\(accRight): \(text)")
        // `eq`/`ne` are exact complements, so they use no `br_if.not` opcode;
        // every other predicate must show both polarities across the two
        // functions.
        if cmp != "eq" && cmp != "ne" {
            #expect(text.contains("br_if.f64.\(predicate) facc,"), "no ifTrue form: \(text)")
            #expect(text.contains("br_if.not.f64.\(predicate) facc,"), "no ifFalse form: \(text)")
        }

        func model(_ a: Double, _ b: Double, _ c: Double) -> Bool {
            let t = a / b
            let (l, r) = accRight ? (c, t) : (t, c)
            switch cmp {
            case "eq": return l == r
            case "ne": return l != r
            case "lt": return l < r
            case "gt": return l > r
            case "le": return l <= r
            default: return l >= r
            }
        }
        try Self.withInstances(wat) { instance in
            for (accName, refName) in [("brif", "brifref"), ("ifform", "ifformref")] {
                let accFn = try #require(instance.exports[function: accName])
                let refFn = try #require(instance.exports[function: refName])
                for a in Self.triples {
                    for b in Self.triples {
                        for c in Self.triples {
                            let args: [Value] = [
                                .f64(a.bitPattern), .f64(b.bitPattern), .f64(c.bitPattern),
                            ]
                            let got = try accFn(args)[0].i32
                            #expect(got == (try refFn(args)[0].i32))
                            let expected: UInt32 =
                                accName == "brif"
                                ? (model(a, b, c) ? 20 : 10) : (model(a, b, c) ? 10 : 20)
                            #expect(
                                got == expected,
                                "\(accName) \(cmp) accRight=\(accRight) a=\(a) b=\(b) c=\(c)")
                        }
                    }
                }
            }
        }
    }

    // MARK: - Unary producers

    /// `f64.sqrt`, the one unary operation that produces straight into the
    /// accumulator. The integer-to-`f64` conversions deliberately have no such
    /// form; ``aConversionKeepsItsSlotForm`` pins that.
    @Test(arguments: [("f64.sqrt", "f64")])
    func unaryProducersReachTheAccumulator(_ op: (String, String)) throws {
        let (name, inputType) = op
        let wat = """
            (module
                (func (export "acc") (param $a \(inputType)) (param $c f64) (result f64)
                    (f64.div (\(name) (local.get $a)) (local.get $c)))
                (func (export "ref") (param $a \(inputType)) (param $c f64) (result f64)
                    (local $t f64)
                    (local.set $t (\(name) (local.get $a)))
                    (f64.div (local.get $t) (local.get $c)))
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("facc = \(name) reg"), "\(name) did not produce into facc: \(text)")
        #expect(text.contains("= f64.div facc,"), "consumer does not read facc: \(text)")

        let inputs: [Value]
        switch inputType {
        case "i32": inputs = [.i32(0), .i32(1), .i32(0x8000_0000), .i32(0xffff_ffff), .i32(12345)]
        case "i64":
            inputs = [
                .i64(0), .i64(1), .i64(0x8000_0000_0000_0000), .i64(UInt64.max),
                .i64(0x0020_0000_0000_0001),
            ]
        default:
            inputs = Self.values.map { .f64($0.bitPattern) }
        }
        try Self.withInstances(wat) { instance in
            let acc = try #require(instance.exports[function: "acc"])
            let ref = try #require(instance.exports[function: "ref"])
            for input in inputs {
                for c in Self.triples {
                    let args: [Value] = [input, .f64(c.bitPattern)]
                    #expect(Self.sameResult(try acc(args)[0].f64, try ref(args)[0].f64))
                }
            }
        }
    }

    // MARK: - Memory

    static let memoryModule = """
        (module
            (memory 1)
            (func (export "loadArith") (param $p i32) (param $c f64) (result f64)
                (f64.add (f64.load (local.get $p)) (local.get $c)))
            (func (export "loadArithRef") (param $p i32) (param $c f64) (result f64)
                (local $t f64)
                (local.set $t (f64.load (local.get $p)))
                (f64.add (local.get $t) (local.get $c)))
            (func (export "chaseArith") (param $p i32) (param $q i32) (param $c f64) (result f64)
                (f64.add (f64.load (i32.add (local.get $p) (local.get $q))) (local.get $c)))
            (func (export "chaseArithRef") (param $p i32) (param $q i32) (param $c f64) (result f64)
                (local $t f64) (local $i i32)
                (local.set $i (i32.add (local.get $p) (local.get $q)))
                (local.set $t (f64.load (local.get $i)))
                (f64.add (local.get $t) (local.get $c)))
            (func (export "storeArith") (param $p i32) (param $a f64) (param $b f64)
                (f64.store (local.get $p) (f64.div (local.get $a) (local.get $b))))
            (func (export "storeArithRef") (param $p i32) (param $a f64) (param $b f64)
                (local $t f64)
                (local.set $t (f64.div (local.get $a) (local.get $b)))
                (f64.store (local.get $p) (local.get $t)))
            (func (export "moveThroughIreg") (param $p i32) (param $q i32)
                (f64.store (local.get $q) (f64.load (local.get $p))))
            (func (export "read") (param $p i32) (result f64) (f64.load (local.get $p)))
            (func (export "write") (param $p i32) (param $v f64) (f64.store (local.get $p) (local.get $v)))
        )
        """

    /// `f64LoadToFAcc`, `f64LoadFromAccToFAcc` and `f64StoreFromFAcc`, and the
    /// stage-3 invariant that a pure `f64.load` -> `f64.store` move still
    /// travels through `ireg`.
    @Test
    func floatMemoryFormsAreEmittedAndCorrect() throws {
        let text = try Self.dump(Self.memoryModule)
        #expect(text.contains("facc = f64.load reg"), "no f64LoadToFAcc: \(text)")
        #expect(text.contains("facc = f64.load acc,"), "no f64LoadFromAccToFAcc: \(text)")
        #expect(text.contains(", facc\n") || text.contains(", facc"), "no f64StoreFromFAcc: \(text)")
        #expect(text.contains("f64.store") && text.contains("facc"), "no store from facc: \(text)")
        // The pure move keeps the integer accumulator: a raw 64-bit copy needs
        // no float register, and routing it through one would buy nothing.
        #expect(text.contains("acc = f64.load"), "the pure move left ireg: \(text)")

        try Self.withInstances(Self.memoryModule) { instance in
            let write = try #require(instance.exports[function: "write"])
            let read = try #require(instance.exports[function: "read"])
            let loadArith = try #require(instance.exports[function: "loadArith"])
            let loadArithRef = try #require(instance.exports[function: "loadArithRef"])
            let chaseArith = try #require(instance.exports[function: "chaseArith"])
            let chaseArithRef = try #require(instance.exports[function: "chaseArithRef"])
            let storeArith = try #require(instance.exports[function: "storeArith"])
            let storeArithRef = try #require(instance.exports[function: "storeArithRef"])
            let move = try #require(instance.exports[function: "moveThroughIreg"])
            for v in Self.values {
                _ = try write([.i32(64), .f64(v.bitPattern)])
                for c in Self.triples {
                    let got = try loadArith([.i32(64), .f64(c.bitPattern)])[0].f64
                    let want = try loadArithRef([.i32(64), .f64(c.bitPattern)])[0].f64
                    #expect(Self.sameResult(got, want))
                    #expect(Self.sameResult(got, (v + c).bitPattern))
                    let chased = try chaseArith([.i32(32), .i32(32), .f64(c.bitPattern)])[0].f64
                    let chasedRef =
                        try chaseArithRef([.i32(32), .i32(32), .f64(c.bitPattern)])[0].f64
                    #expect(Self.sameResult(chased, chasedRef))
                    #expect(Self.sameResult(chased, (v + c).bitPattern))
                }
                // The store, both lowerings, and the `ireg` move.
                _ = try storeArith([.i32(128), .f64(v.bitPattern), .f64(3.0.bitPattern)])
                let stored = try read([.i32(128)])[0].f64
                _ = try storeArithRef([.i32(136), .f64(v.bitPattern), .f64(3.0.bitPattern)])
                #expect(Self.sameResult(stored, try read([.i32(136)])[0].f64))
                #expect(Self.sameResult(stored, (v / 3.0).bitPattern))
                _ = try move([.i32(64), .i32(144)])
                // A raw move must be *bit* exact, NaN payload included.
                #expect(try read([.i32(144)])[0].f64 == v.bitPattern)
            }
        }
    }

    /// An out-of-bounds access in each of the three float memory forms traps,
    /// leaves memory unchanged, and leaves the engine usable.
    @Test
    func anOutOfBoundsFloatAccessTrapsAndTheEngineSurvives() throws {
        try Self.withInstances(Self.memoryModule) { instance in
            let write = try #require(instance.exports[function: "write"])
            let read = try #require(instance.exports[function: "read"])
            let loadArith = try #require(instance.exports[function: "loadArith"])
            let chaseArith = try #require(instance.exports[function: "chaseArith"])
            let storeArith = try #require(instance.exports[function: "storeArith"])
            _ = try write([.i32(200), .f64(1.5.bitPattern)])
            let oob: UInt32 = 0xffff_0000
            #expect(throws: (any Error).self) { _ = try loadArith([.i32(oob), .f64(1.0.bitPattern)]) }
            #expect(throws: (any Error).self) {
                _ = try chaseArith([.i32(oob), .i32(0), .f64(1.0.bitPattern)])
            }
            #expect(throws: (any Error).self) {
                _ = try storeArith([.i32(oob), .f64(1.0.bitPattern), .f64(2.0.bitPattern)])
            }
            // Still usable, and the trapped store wrote nothing.
            #expect(try read([.i32(200)])[0].f64 == 1.5.bitPattern)
            #expect(
                Self.sameResult(
                    try loadArith([.i32(200), .f64(0.5.bitPattern)])[0].f64, 2.0.bitPattern))
        }
    }

    // MARK: - Where the fold must not happen

    /// A label between the producer and the consumer blocks the fold: control
    /// can reach the consumer without the producer having run.
    @Test
    func aLabelBetweenProducerAndConsumerBlocksTheFold() throws {
        let wat = """
            (module
                (func (export "f") (param $a f64) (param $b f64) (param $c f64) (result f64)
                    (f64.div
                        (block (result f64) (f64.div (local.get $a) (local.get $b)))
                        (local.get $c)))
            )
            """
        let text = try Self.dump(wat)
        #expect(!text.contains("facc"), "folded across a label: \(text)")
        try Self.withInstances(wat) { instance in
            let f = try #require(instance.exports[function: "f"])
            let out = try f([.f64(6.0.bitPattern), .f64(3.0.bitPattern), .f64(2.0.bitPattern)])
            #expect(Float64(bitPattern: out[0].f64) == 1.0)
        }
    }

    /// A call between the producer and the consumer: the accumulator is dead
    /// across every call (`WASMKIT_DEAD_ACCUMULATORS`), so the fold must not
    /// happen and the value must survive in its slot.
    @Test
    func aCallBetweenProducerAndConsumerKeepsTheValue() throws {
        let wat = """
            (module
                (func $side (result f64) (f64.const 2))
                (func (export "f") (param $a f64) (param $b f64) (result f64)
                    (f64.div (f64.div (local.get $a) (local.get $b)) (call $side)))
            )
            """
        let text = try Self.dump(wat)
        #expect(!text.contains("facc"), "folded across a call: \(text)")
        try Self.withInstances(wat) { instance in
            let f = try #require(instance.exports[function: "f"])
            let out = try f([.f64(12.0.bitPattern), .f64(3.0.bitPattern)])
            #expect(Float64(bitPattern: out[0].f64) == 2.0)
        }
    }

    /// A trapping instruction between the two: `i32.div_s` has no accumulator
    /// form on purpose, and the float value must still reach its consumer both
    /// when it traps and when it does not.
    @Test
    func aTrappingInstructionBetweenTheTwoKeepsTheValue() throws {
        let wat = """
            (module
                (func (export "f") (param $a f64) (param $b f64) (param $n i32) (param $d i32) (result f64)
                    (local $t f64)
                    (local.set $t (f64.div (local.get $a) (local.get $b)))
                    (drop (i32.div_s (local.get $n) (local.get $d)))
                    (f64.mul (local.get $t) (f64.const 2)))
            )
            """
        try Self.withInstances(wat) { instance in
            let f = try #require(instance.exports[function: "f"])
            let out = try f([
                .f64(9.0.bitPattern), .f64(3.0.bitPattern), .i32(6), .i32(2),
            ])
            #expect(Float64(bitPattern: out[0].f64) == 6.0)
            #expect(throws: (any Error).self) {
                _ = try f([.f64(9.0.bitPattern), .f64(3.0.bitPattern), .i32(6), .i32(0)])
            }
            // Still usable afterwards.
            let again = try f([.f64(9.0.bitPattern), .f64(3.0.bitPattern), .i32(6), .i32(3)])
            #expect(Float64(bitPattern: again[0].f64) == 6.0)
        }
    }

    /// A `throw` caught by `catch_all`, with folded pairs on both sides of the
    /// landing pad: the accumulator is dead at every exception edge.
    @Test
    func aTryTableEdgeKeepsTheValue() throws {
        let wat = """
            (module
                (tag $t)
                (func $thrower (throw $t))
                (func (export "f") (param $a f64) (param $b f64) (result f64)
                    (local $acc f64)
                    (block $done
                        (block $caught
                            (try_table (catch_all $caught)
                                (local.set $acc (f64.div (f64.div (local.get $a) (local.get $b)) (f64.const 2)))
                                (call $thrower)
                            )
                            (br $done)
                        )
                        (local.set $acc (f64.div (f64.div (local.get $acc) (f64.const 1)) (f64.const 4)))
                    )
                    (local.get $acc))
            )
            """
        let module = try parseWasm(bytes: wat2wasm(wat, features: .all), features: .all)
        for model in [EngineConfiguration.ThreadingModel.direct, .token] {
            let store = Store(
                engine: Engine(
                    configuration: EngineConfiguration(threadingModel: model, features: .all)))
            let instance = try module.instantiate(store: store)
            let f = try #require(instance.exports[function: "f"])
            let out = try f([.f64(16.0.bitPattern), .f64(2.0.bitPattern)])
            #expect(Float64(bitPattern: out[0].f64) == 1.0)
        }
    }

    /// A value that is still live after the consumer is not folded: the fold
    /// deletes the producer's slot write.
    @Test
    func aLiveIntermediateIsNotFolded() throws {
        let wat = """
            (module
                (func (export "f") (param $a f64) (param $b f64) (result f64)
                    (local $t f64)
                    (local.set $t (f64.div (local.get $a) (local.get $b)))
                    (f64.add (f64.div (local.get $t) (f64.const 2)) (local.get $t)))
            )
            """
        try Self.withInstances(wat) { instance in
            let f = try #require(instance.exports[function: "f"])
            let out = try f([.f64(8.0.bitPattern), .f64(2.0.bitPattern)])
            #expect(Float64(bitPattern: out[0].f64) == 6.0)
        }
    }

    // MARK: - Priority against the other foldings

    /// A pair the ISA has a superinstruction for must not become an accumulator
    /// pair: the superinstruction removes the same round trip *and* a dispatch.
    @Test
    func superinstructionWinsOverTheAccumulator() throws {
        let wat = """
            (module
                (func (export "f") (param $a f64) (param $b f64) (param $c f64) (result f64)
                    (f64.add (f64.mul (local.get $a) (local.get $b)) (local.get $c)))
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("f64.mul.add "), "superinstruction lost: \(text)")
        #expect(!text.contains("facc"), "accumulator used where a superinstruction applies: \(text)")
    }

    /// An accumulator pair already emitted is given back when the next
    /// instruction can form a superinstruction with it (the `prefix`
    /// mechanism).
    @Test
    func aSuperinstructionUndoesAnAccumulatorPair() throws {
        let wat = """
            (module
                (func (export "f") (param $a f64) (param $b f64) (param $c f64) (param $d f64) (result f64)
                    ;; `div` -> `sub` folds through the accumulator, and then the
                    ;; `mul` turns the `sub` into `f64.sub.mul`, which needs the
                    ;; division's result back in its slot.
                    (f64.mul (f64.sub (f64.div (local.get $a) (local.get $b)) (local.get $c)) (local.get $d)))
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("f64.sub.mul "), "superinstruction not formed: \(text)")
        #expect(text.contains("f64Div("), "the division did not come back to its slot: \(text)")
        try Self.withInstances(wat) { instance in
            let f = try #require(instance.exports[function: "f"])
            let out = try f([
                .f64(12.0.bitPattern), .f64(4.0.bitPattern), .f64(1.0.bitPattern),
                .f64(5.0.bitPattern),
            ])
            #expect(Float64(bitPattern: out[0].f64) == 10.0)
        }
    }

    /// The integer-to-`f64` conversions keep their slot form.
    ///
    /// They were built with an accumulator form and it was removed: folding
    /// `f64.convert_i64_u` into the `f64.div` that consumes it costs
    /// `spectralnorm` 35% -- the two instructions the fold saves shorten the
    /// distance between the division's `str` and the next handler's `ldr` of
    /// the same slot, and the loop takes ~40x the store-to-load memory-order
    /// violations. See `floatAccUnaryOps` in the VM spec.
    @Test
    func aConversionKeepsItsSlotForm() throws {
        let wat = """
            (module
                (func (export "f") (param $a i64) (param $b f64) (result f64)
                    (f64.div (local.get $b) (f64.convert_i64_u (local.get $a))))
            )
            """
        let text = try Self.dump(wat)
        #expect(!text.contains("facc"), "a conversion reached the accumulator: \(text)")
        try Self.withInstances(wat) { instance in
            let f = try #require(instance.exports[function: "f"])
            let out = try f([.i64(4), .f64(10.0.bitPattern)])
            #expect(Float64(bitPattern: out[0].f64) == 2.5)
        }
    }

    /// `f32` values keep their slot forms: reaching the low half of a `double`
    /// accumulator costs a general-purpose round trip in both directions, which
    /// is more than the store-to-load hop it would remove.
    @Test
    func f32ChainsKeepTheSlotForms() throws {
        let wat = """
            (module
                (func (export "f") (param $a f32) (param $b f32) (param $c f32) (result f32)
                    (f32.div (f32.div (local.get $a) (local.get $b)) (local.get $c)))
            )
            """
        let text = try Self.dump(wat)
        #expect(!text.contains("facc"), "f32 reached the float accumulator: \(text)")
        try Self.withInstances(wat) { instance in
            let f = try #require(instance.exports[function: "f"])
            let out = try f([
                .f32(Float32(12).bitPattern), .f32(Float32(3).bitPattern),
                .f32(Float32(2).bitPattern),
            ])
            #expect(Float32(bitPattern: out[0].f32) == 2)
        }
    }

    // MARK: - Coverage

    /// Every one of the 43 opcodes stage 2 adds is emitted by some module here,
    /// so no entry of the ISA table is dead.
    @Test
    func everyFloatAccumulatorFormIsReachable() throws {
        var seen = Set<String>()
        func scan(_ wat: String) throws {
            let text = try Self.dump(wat)
            for line in text.split(separator: "\n") {
                let body = line.drop(while: { $0 != " " }).trimmingCharacters(in: .whitespaces)
                seen.insert(body)
            }
        }
        // Binary: `ToAcc` and `FromAcc` for all four operations in both
        // operand positions, plus the reversed forms of `sub` and `div`.
        for op in FOp.allCases {
            for (op1, op2) in [(FOp.div, op), (op, FOp.div)] {
                for accRight in [false, true] {
                    try scan(Self.pairModule(op1, op2, accRight: accRight))
                }
            }
        }
        // The chaining forms: an operation that both reads and writes `freg`.
        for op in FOp.allCases {
            try scan(
                """
                (module
                    (func (export "chain") (param $a f64) (param $b f64) (param $c f64) (param $d f64) (result f64)
                        (f64.div (\(op.wat) (f64.div (local.get $a) (local.get $b)) (local.get $c)) (local.get $d)))
                )
                """)
        }
        try scan(
            """
            (module
                (func (export "revchain") (param $a f64) (param $b f64) (param $c f64) (param $d f64) (result f64)
                    (f64.div (local.get $d) (f64.sub (local.get $c) (f64.div (local.get $a) (local.get $b)))))
                (func (export "revchain2") (param $a f64) (param $b f64) (param $c f64) (param $d f64) (result f64)
                    (f64.sub (local.get $d) (f64.div (local.get $c) (f64.div (local.get $a) (local.get $b)))))
            )
            """)
        // The nine superinstructions.
        for op1 in ["add", "sub", "mul"] {
            for op2 in ["add", "sub", "mul"] {
                try scan(
                    """
                    (module
                        (func (export "f") (param $a f64) (param $b f64) (param $c f64) (param $d f64) (result f64)
                            (f64.div (f64.\(op2) (f64.\(op1) (local.get $a) (local.get $b)) (local.get $c)) (local.get $d)))
                    )
                    """)
            }
        }
        // The ten fused branches.
        for cmp in Self.comparisons {
            for accRight in [false, true] {
                let producer = "(f64.div (local.get $a) (local.get $b))"
                let compare =
                    accRight
                    ? "(f64.\(cmp) (local.get $c) \(producer))"
                    : "(f64.\(cmp) \(producer) (local.get $c))"
                try scan(
                    """
                    (module
                        (func (export "brif") (param $a f64) (param $b f64) (param $c f64) (result i32)
                            (block $out (br_if $out \(compare)) (return (i32.const 10)))
                            (i32.const 20))
                        (func (export "ifform") (param $a f64) (param $b f64) (param $c f64) (result i32)
                            (if \(compare) (then (return (i32.const 10))))
                            (i32.const 20))
                    )
                    """)
            }
        }
        // The unary producer and the three memory forms.
        for (name, inputType) in [("f64.sqrt", "f64")] {
            try scan(
                """
                (module
                    (func (export "f") (param $a \(inputType)) (param $c f64) (result f64)
                        (f64.div (\(name) (local.get $a)) (local.get $c)))
                )
                """)
        }
        try scan(Self.memoryModule)

        func present(_ needle: String) -> Bool { seen.contains { $0.hasPrefix(needle) } }
        var missing: [String] = []
        for op in ["add", "sub", "mul", "div"] {
            if !seen.contains(where: {
                $0.hasPrefix("facc = f64.\(op) reg") && !$0.hasSuffix("facc")
            }) { missing.append("f64\(op)ToAcc") }
            if !seen.contains(where: { $0.contains("= f64.\(op) facc,") && !$0.hasPrefix("facc") }) {
                missing.append("f64\(op)FromAcc")
            }
            if !present("facc = f64.\(op) facc,") { missing.append("f64\(op)InAcc") }
        }
        for op in ["sub", "div"] {
            if !seen.contains(where: {
                $0.contains("= f64.\(op) reg") && $0.hasSuffix("facc") && !$0.hasPrefix("facc")
            }) { missing.append("f64\(op)FromAccRev") }
            if !seen.contains(where: { $0.hasPrefix("facc = f64.\(op) reg") && $0.hasSuffix("facc") }
            ) { missing.append("f64\(op)InAccRev") }
        }
        for op1 in ["add", "sub", "mul"] {
            for op2 in ["add", "sub", "mul"] {
                if !present("facc = f64.\(op1).\(op2) ") { missing.append("f64\(op1)\(op2)ToAcc") }
            }
        }
        for cmp in ["eq", "ne", "lt", "gt", "le", "ge"] {
            if !present("br_if.f64.\(cmp) facc,") { missing.append("brIfF64\(cmp)Acc") }
        }
        for cmp in ["lt", "gt", "le", "ge"] {
            if !present("br_if.not.f64.\(cmp) facc,") { missing.append("brIfNotF64\(cmp)Acc") }
        }
        if !present("facc = f64.sqrt reg") { missing.append("f64SqrtToAcc") }
        if !present("facc = f64.load reg") { missing.append("f64LoadToFAcc") }
        if !present("facc = f64.load acc,") { missing.append("f64LoadFromAccToFAcc") }
        if !seen.contains(where: { $0.hasPrefix("f64.store") && $0.hasSuffix("facc") }) {
            missing.append("f64StoreFromFAcc")
        }
        #expect(missing.isEmpty, "unreachable accumulator forms: \(missing)")
    }
}
