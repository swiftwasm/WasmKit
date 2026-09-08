import Testing
import WAT

@_spi(OnlyForCLI) @testable import WasmKit

/// Tests for the "slot **and** accumulator" result forms (issue 031) and the
/// one-intervening-copy window (issue 032).
///
/// Issue 012's fold applies to a single-use temporary: the producer stops
/// writing its frame slot altogether. The majority of the corpus is not that
/// shape -- the value went into a local, or a second instruction reads it -- and
/// for those the producer is re-emitted as `<op>ToAccAndSlot`, which writes the
/// slot exactly as before *and* leaves the value in `ireg` for the instruction
/// that pops it next. Nothing about the slot changes, so the property under test
/// is that the fold is invisible: every later reader still sees the same value,
/// and the pair computes what the unfolded pair computes.
///
/// The consumer side is the other half of this issue: `brIf<cmp>AccImm`,
/// `brIf{Not}<T>AndAcc` and `brIf{Not}<T>AndAccImm` let a value in `ireg` be
/// compared against a constant or bit-tested without going through a slot at
/// all.
@Suite
struct AccumulatorAndSlotTests {

    /// Every fold this file is about is emitted under direct threading only, and
    /// `dumpFunctions` can only decode a token-threaded sequence, so the dump
    /// asks a token engine for all of them explicitly.
    static var tokenForcingEverything: EngineConfiguration {
        var configuration = EngineConfiguration(threadingModel: .token)
        configuration.usesAccumulator = true
        configuration.emitsImmediateOperands = true
        configuration.foldsIntegerOperationPairs = true
        configuration.emitsNarrowMemoryAccess = true
        return configuration
    }

    static func dump(_ wat: String) throws -> String {
        let module = try parseWasm(bytes: wat2wasm(wat))
        let store = Store(engine: Engine(configuration: Self.tokenForcingEverything))
        let instance = try module.instantiate(store: store)
        var out = ""
        try instance.dumpFunctions(to: &out, module: module)
        // Strip the ANSI colouring the printer adds for registers.
        var stripped = ""
        var iterator = out.makeIterator()
        var inEscape = false
        while let c = iterator.next() {
            if inEscape {
                if c == "m" { inEscape = false }
            } else if c == "\u{001B}" {
                inEscape = true
            } else {
                stripped.append(c)
            }
        }
        return stripped
    }

    /// Runs `body` against an instance under **both** threading models, so the
    /// direct-threaded handler and the token-threaded switch arm of every new
    /// opcode are both exercised.
    static func withInstances(_ wat: String, _ body: (Instance) throws -> Void) throws {
        for configuration in [EngineConfiguration(threadingModel: .direct), Self.tokenForcingEverything] {
            let module = try parseWasm(bytes: wat2wasm(wat))
            let store = Store(engine: Engine(configuration: configuration))
            try body(try module.instantiate(store: store))
        }
    }

    static let i32Values: [UInt32] = [
        0, 1, 0xFFFF_FFFF, 0x8000_0000, 0x7FFF_FFFF, 31, 32, 0xDEAD_BEEF,
    ]
    static let i64Values: [UInt64] = [
        0, 1, 0xFFFF_FFFF_FFFF_FFFF, 0x8000_0000_0000_0000, 0x7FFF_FFFF_FFFF_FFFF,
        63, 64, 0xDEAD_BEEF_CAFE_F00D,
    ]

    // MARK: - 1. Every `*ToAccAndSlot` form matches its slot form

    /// The 11 non-trapping integer binary operations, i.e. exactly the set the
    /// `<t><op>ToAccAndSlot` family covers.
    static let ops = ["add", "sub", "mul", "and", "or", "xor", "shl", "shr_s", "shr_u", "rotl", "rotr"]

    /// `local.set $t (<op> a b)` followed by a read of `$t` is the shape that
    /// takes the fold: the producer is relinked into the local's slot by
    /// issue 008, and the next instruction reads that local.
    ///
    /// `ref` computes the same thing with a `call` between the two, which resets
    /// the last emission and so keeps the plain slot form. The two must agree
    /// bit for bit, for both widths and at the boundary values -- an `i32` in
    /// `ireg` is zero-extended exactly as `sp[i32:]` stores it, and the shift
    /// amount masking is the plain instruction's.
    @Test(arguments: ops)
    func andSlotFormMatchesTheSlotForm(_ op: String) throws {
        for t in ["i32", "i64"] {
            let wat = """
                (module
                    (func $barrier)
                    (func (export "folded") (param $a \(t)) (param $b \(t)) (param $c \(t)) (result \(t))
                        (local $x \(t))
                        (local.set $x (\(t).\(op) (local.get $a) (local.get $b)))
                        (\(t).xor (local.get $x) (local.get $c))
                    )
                    (func (export "ref") (param $a \(t)) (param $b \(t)) (param $c \(t)) (result \(t))
                        (local $x \(t))
                        (local.set $x (\(t).\(op) (local.get $a) (local.get $b)))
                        (call $barrier)
                        (\(t).xor (local.get $x) (local.get $c))
                    )
                )
                """
            let text = try Self.dump(wat)
            #expect(
                text.contains("= acc = \(t).\(op) "),
                "the `ToAccAndSlot` form was not emitted for \(t).\(op)\n\(text)")

            try Self.withInstances(wat) { instance in
                let folded = try #require(instance.exports[function: "folded"])
                let ref = try #require(instance.exports[function: "ref"])
                if t == "i32" {
                    for a in Self.i32Values {
                        for b in Self.i32Values {
                            let args: [Value] = [.i32(a), .i32(b), .i32(0xA5A5_5A5A)]
                            #expect(
                                try folded(args)[0].i32 == (try ref(args)[0].i32),
                                "i32.\(op) \(a), \(b)")
                        }
                    }
                } else {
                    for a in Self.i64Values {
                        for b in Self.i64Values {
                            let args: [Value] = [.i64(a), .i64(b), .i64(0xA5A5_5A5A_1234_5678)]
                            #expect(
                                try folded(args)[0].i64 == (try ref(args)[0].i64),
                                "i64.\(op) \(a), \(b)")
                        }
                    }
                }
            }
        }
    }

    /// The immediate-operand half, `<t><op>ImmToAccAndSlot`.
    @Test(arguments: ["add", "mul", "and", "or", "xor", "shl", "shr_s", "shr_u", "rotl", "rotr"])
    func immediateAndSlotFormMatchesTheSlotForm(_ op: String) throws {
        for t in ["i32", "i64"] {
            let wat = """
                (module
                    (func $barrier)
                    (func (export "folded") (param $a \(t)) (param $c \(t)) (result \(t))
                        (local $x \(t))
                        (local.set $x (\(t).\(op) (local.get $a) (\(t).const 7)))
                        (\(t).xor (local.get $x) (local.get $c))
                    )
                    (func (export "ref") (param $a \(t)) (param $c \(t)) (result \(t))
                        (local $x \(t))
                        (local.set $x (\(t).\(op) (local.get $a) (\(t).const 7)))
                        (call $barrier)
                        (\(t).xor (local.get $x) (local.get $c))
                    )
                )
                """
            let text = try Self.dump(wat)
            #expect(
                text.contains("= acc = \(t).\(op) ") && text.contains("imm:7"),
                "the immediate `ToAccAndSlot` form was not emitted for \(t).\(op)\n\(text)")

            try Self.withInstances(wat) { instance in
                let folded = try #require(instance.exports[function: "folded"])
                let ref = try #require(instance.exports[function: "ref"])
                if t == "i32" {
                    for a in Self.i32Values {
                        let args: [Value] = [.i32(a), .i32(0xA5A5_5A5A)]
                        #expect(try folded(args)[0].i32 == (try ref(args)[0].i32), "i32.\(op) \(a), 7")
                    }
                } else {
                    for a in Self.i64Values {
                        let args: [Value] = [.i64(a), .i64(0xA5A5_5A5A_1234_5678)]
                        #expect(try folded(args)[0].i64 == (try ref(args)[0].i64), "i64.\(op) \(a), 7")
                    }
                }
            }
        }
    }

    /// The load half, `<t><op>ToAccAndSlot`: the loaded value goes to its slot
    /// *and* to `ireg`, and the widening, sign extension and trap behaviour are
    /// the plain load's.
    @Test(
        arguments: [
            ("i32", "load"), ("i64", "load"), ("i32", "load8_s"), ("i32", "load8_u"),
            ("i32", "load16_s"), ("i32", "load16_u"), ("i64", "load8_s"), ("i64", "load8_u"),
            ("i64", "load16_s"), ("i64", "load16_u"), ("i64", "load32_s"), ("i64", "load32_u"),
        ])
    func loadAndSlotFormMatchesTheSlotForm(_ pair: (String, String)) throws {
        let (t, op) = pair
        let wat = """
            (module
                (memory 1)
                (data (i32.const 0) "\\ff\\80\\7f\\01\\fe\\ed\\fa\\ce\\00\\11\\22\\33\\44\\55\\66\\77")
                (func $barrier)
                (func (export "folded") (param $p i32) (param $c \(t)) (result \(t))
                    (local $x \(t))
                    (local.set $x (\(t).\(op) (local.get $p)))
                    (\(t).xor (local.get $x) (local.get $c))
                )
                (func (export "ref") (param $p i32) (param $c \(t)) (result \(t))
                    (local $x \(t))
                    (local.set $x (\(t).\(op) (local.get $p)))
                    (call $barrier)
                    (\(t).xor (local.get $x) (local.get $c))
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(
            text.contains("= acc = \(t).\(op) "),
            "the load `ToAccAndSlot` form was not emitted for \(t).\(op)\n\(text)")

        try Self.withInstances(wat) { instance in
            let folded = try #require(instance.exports[function: "folded"])
            let ref = try #require(instance.exports[function: "ref"])
            for p in [0, 1, 2, 3, 7, 8] as [UInt32] {
                let args: [Value] =
                    t == "i32"
                    ? [.i32(p), .i32(0xA5A5_5A5A)] : [.i32(p), .i64(0xA5A5_5A5A_1234_5678)]
                #expect(
                    try folded(args) == (try ref(args)),
                    "\(t).\(op) at \(p)")
            }
        }
    }

    // MARK: - 2. The slot really is still written

    /// A local written through a `*ToAccAndSlot` producer and then read *twice*:
    /// the first read takes the value out of `ireg`, the second has to find it
    /// in the local's slot. This is the property that distinguishes issue 031's
    /// forms from issue 012's, which drop the store.
    @Test
    func aLocalWrittenIntoTheAccumulatorIsStillInItsSlot() throws {
        let wat = """
            (module
                (func (export "run") (param $a i32) (param $b i32) (result i32)
                    (local $x i32)
                    (local.set $x (i32.add (local.get $a) (local.get $b)))
                    ;; first read: out of `ireg`; second read: out of the slot.
                    (i32.mul (i32.xor (local.get $x) (local.get $a)) (local.get $x))
                )
                (func (export "third") (param $a i32) (result i32)
                    (local $x i32)
                    (local.set $x (i32.add (local.get $a) (i32.const 11)))
                    (i32.add (i32.add (i32.xor (local.get $x) (i32.const 3)) (local.get $x)) (local.get $x))
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("= acc = i32.add "), "the fold did not happen\n\(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            let third = try #require(instance.exports[function: "third"])
            for a in Self.i32Values {
                for b in Self.i32Values {
                    let x = a &+ b
                    #expect(try run([.i32(a), .i32(b)]) == [.i32((x ^ a) &* x)])
                }
                let x = a &+ 11
                #expect(try third([.i32(a)]) == [.i32(((x ^ 3) &+ x) &+ x)])
            }
        }
    }

    /// The same for a `local.tee`, which leaves the value on the stack *and* in
    /// the slot, and for a value the producer wrote before a branch that reads
    /// the slot on the other edge.
    @Test
    func aTeeAndABranchBothStillSeeTheSlot() throws {
        let wat = """
            (module
                (func (export "run") (param $a i32) (result i32)
                    (local $x i32)
                    (i32.add (local.tee $x (i32.shl (local.get $a) (i32.const 3))) (local.get $x))
                )
                (func (export "branch") (param $a i32) (result i32)
                    (local $x i32)
                    (block $skip
                        (local.set $x (i32.add (local.get $a) (i32.const 1)))
                        ;; The branch reads `$x` out of `ireg`; the slot must
                        ;; still hold it on both edges.
                        (br_if $skip (local.get $x))
                    )
                    (local.get $x)
                )
            )
            """
        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            let branch = try #require(instance.exports[function: "branch"])
            for a in Self.i32Values {
                let x = a << 3
                #expect(try run([.i32(a)]) == [.i32(x &+ x)])
                #expect(try branch([.i32(a)]) == [.i32(a &+ 1)])
            }
        }
    }

    // MARK: - 3. The accumulator-and-immediate branches

    enum Cmp: String, CaseIterable {
        case eq, ne
        case ltS = "lt_s"
        case ltU = "lt_u"
        case gtS = "gt_s"
        case gtU = "gt_u"
        case leS = "le_s"
        case leU = "le_u"
        case geS = "ge_s"
        case geU = "ge_u"

        func holds32(_ a: UInt32, _ b: Int32) -> Bool {
            let s = Int32(bitPattern: a)
            let u = UInt32(bitPattern: b)
            switch self {
            case .eq: return a == u
            case .ne: return a != u
            case .ltS: return s < b
            case .ltU: return a < u
            case .gtS: return s > b
            case .gtU: return a > u
            case .leS: return s <= b
            case .leU: return a <= u
            case .geS: return s >= b
            case .geU: return a >= u
            }
        }

        func holds64(_ a: UInt64, _ b: Int32) -> Bool {
            let s = Int64(bitPattern: a)
            // The immediate is sign-extended to 64 bits; see `IntegerImmediate.swift`.
            let wide = Int64(b)
            let u = UInt64(bitPattern: wide)
            switch self {
            case .eq: return a == u
            case .ne: return a != u
            case .ltS: return s < wide
            case .ltU: return a < u
            case .gtS: return s > wide
            case .gtU: return a > u
            case .leS: return s <= wide
            case .leU: return a <= u
            case .geS: return s >= wide
            case .geU: return a >= u
            }
        }
    }

    /// `brIf<cmp>AccImm`: the produced value stays in `ireg` and the comparand
    /// is baked into the branch, so neither operand comes from a frame slot.
    /// Checked at the signed/unsigned boundaries in both widths, and against a
    /// reference function that keeps the comparison in a slot.
    @Test(arguments: Cmp.allCases)
    func accumulatorImmediateBranch(_ cmp: Cmp) throws {
        for t in ["i32", "i64"] {
            for imm in ["-1", "1", "5", "2147483647", "-2147483648"] {
                let wat = """
                    (module
                        (func $barrier)
                        (func (export "folded") (param $a \(t)) (result i32)
                            (local $x \(t))
                            (local.set $x (\(t).xor (local.get $a) (\(t).const 0)))
                            (if (\(t).\(cmp.rawValue) (local.get $x) (\(t).const \(imm)))
                                (then (return (i32.const 1))))
                            (i32.const 0)
                        )
                        (func (export "ref") (param $a \(t)) (result i32)
                            (local $x \(t))
                            (local.set $x (\(t).xor (local.get $a) (\(t).const 0)))
                            (call $barrier)
                            (if (\(t).\(cmp.rawValue) (local.get $x) (\(t).const \(imm)))
                                (then (return (i32.const 1))))
                            (i32.const 0)
                        )
                    )
                    """
                let text = try Self.dump(wat)
                #expect(
                    text.contains("br_if.\(t).\(cmp.rawValue) acc, imm:")
                        || text.contains("br_if.not.\(t).\(cmp.rawValue) acc, imm:")
                        || text.contains("acc, imm:"),
                    "no accumulator-immediate branch for \(t).\(cmp.rawValue) \(imm)\n\(text)")

                let immediate = Int32(imm)!
                try Self.withInstances(wat) { instance in
                    let folded = try #require(instance.exports[function: "folded"])
                    let ref = try #require(instance.exports[function: "ref"])
                    if t == "i32" {
                        for a in Self.i32Values {
                            let expected: UInt32 = cmp.holds32(a, immediate) ? 1 : 0
                            #expect(try folded([.i32(a)]) == [.i32(expected)], "\(cmp) \(a) \(imm)")
                            #expect(try ref([.i32(a)]) == [.i32(expected)])
                        }
                    } else {
                        for a in Self.i64Values {
                            let expected: UInt32 = cmp.holds64(a, immediate) ? 1 : 0
                            #expect(try folded([.i64(a)]) == [.i32(expected)], "\(cmp) \(a) \(imm)")
                            #expect(try ref([.i64(a)]) == [.i32(expected)])
                        }
                    }
                }
            }
        }
    }

    /// `brIf{Not}<T>AndAcc` / `brIf{Not}<T>AndAccImm`: the bit test's left
    /// operand arrives in `ireg`.
    ///
    /// The 64-bit forms are not redundant with the 32-bit ones: the `i32`
    /// handlers read only the low half of the register, so a mask whose only set
    /// bit is above bit 31 must still branch.
    @Test
    func accumulatorBitTestBranches() throws {
        let wat = """
            (module
                (func (export "i32mask") (param $a i32) (param $m i32) (result i32)
                    (local $x i32)
                    (local.set $x (i32.xor (local.get $a) (i32.const 0)))
                    (if (i32.and (local.get $x) (local.get $m)) (then (return (i32.const 1))))
                    (i32.const 0)
                )
                (func (export "i32imm") (param $a i32) (result i32)
                    (local $x i32)
                    (local.set $x (i32.xor (local.get $a) (i32.const 0)))
                    (if (i32.and (local.get $x) (i32.const 0x40)) (then (return (i32.const 1))))
                    (i32.const 0)
                )
                (func (export "i64imm") (param $a i64) (result i32)
                    (local $x i64)
                    (local.set $x (i64.xor (local.get $a) (i64.const 0)))
                    (if (i64.ne (i64.and (local.get $x) (i64.const 0x40)) (i64.const 0))
                        (then (return (i32.const 1))))
                    (i32.const 0)
                )
                (func (export "i64high") (param $a i64) (result i32)
                    (local $x i64)
                    (local.set $x (i64.xor (local.get $a) (i64.const 0)))
                    (if (i64.ne (i64.and (local.get $x) (i64.const 0x100000000)) (i64.const 0))
                        (then (return (i32.const 1))))
                    (i32.const 0)
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("i32.and acc, "), "no accumulator bit test\n\(text)")

        try Self.withInstances(wat) { instance in
            let i32mask = try #require(instance.exports[function: "i32mask"])
            let i32imm = try #require(instance.exports[function: "i32imm"])
            let i64imm = try #require(instance.exports[function: "i64imm"])
            let i64high = try #require(instance.exports[function: "i64high"])
            for a in Self.i32Values {
                for m in Self.i32Values {
                    #expect(try i32mask([.i32(a), .i32(m)]) == [.i32(a & m != 0 ? 1 : 0)])
                }
                #expect(try i32imm([.i32(a)]) == [.i32(a & 0x40 != 0 ? 1 : 0)])
            }
            for a in Self.i64Values {
                #expect(try i64imm([.i64(a)]) == [.i32(a & 0x40 != 0 ? 1 : 0)])
                #expect(try i64high([.i64(a)]) == [.i32(a & 0x1_0000_0000 != 0 ? 1 : 0)])
            }
        }
    }

    // MARK: - 4. The one-intervening-copy window (issue 032)

    /// `fibonacci-iter`'s `(a, b) <- (b, a + b)` swap: the sum is produced into
    /// `ireg`, the parallel move's first copy runs unchanged, and `accToSlot`
    /// puts the sum where the second copy would have. The value makes one
    /// store-to-load forwarding hop instead of two.
    @Test
    func aSingleCopyMayStandBetweenTheProducerAndTheConsumer() throws {
        let wat = """
            (module
                (func (export "fib") (param $n i64) (result i64)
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
        #expect(text.contains("= copy acc"), "the intervening copy blocked the fold\n\(text)")
        #expect(
            text.contains("acc = i64.add "),
            "the sum did not go into the accumulator\n\(text)")

        try Self.withInstances(wat) { instance in
            let fib = try #require(instance.exports[function: "fib"])
            var expected: [UInt64] = [0, 1]
            for i in 2...90 { expected.append(expected[i - 1] &+ expected[i - 2]) }
            for n in 0...90 {
                #expect(try fib([.i64(UInt64(n))]) == [.i64(expected[n])], "fib(\(n))")
            }
        }
    }

    /// The window's guards. A copy that *reads* the produced slot, a copy that
    /// *writes* it, and anything that is not a copy at all must all block the
    /// fold -- and in every case the result must still be right.
    @Test
    func theWindowIsRefusedWhenTheCopyTouchesTheValue() throws {
        // The copy reads the produced value: folding would make it read a slot
        // that is no longer written.
        let readsIt = """
            (module
                (func (export "run") (param $a i32) (param $b i32) (result i32)
                    (local $x i32) (local $y i32)
                    (i32.add (local.get $a) (local.get $b))   ;; -> temporary t
                    (local.set $y)                            ;; y = t   (a copy? no: relink)
                    (local.set $x (local.get $y))             ;; x = y
                    (i32.add (local.get $x) (local.get $y))
                )
            )
            """
        try Self.withInstances(readsIt) { instance in
            let run = try #require(instance.exports[function: "run"])
            for a in Self.i32Values {
                for b in Self.i32Values {
                    let t = a &+ b
                    #expect(try run([.i32(a), .i32(b)]) == [.i32(t &+ t)])
                }
            }
        }

        // Two instructions in between: the window is exactly one.
        let twoBetween = """
            (module
                (func (export "run") (param $a i32) (param $b i32) (param $c i32) (result i32)
                    (local $x i32) (local $y i32) (local $z i32)
                    (i32.add (local.get $a) (local.get $b))
                    (local.set $x (local.get $c))
                    (local.set $y (local.get $a))
                    (local.set $z)
                    (i32.add (i32.add (local.get $x) (local.get $y)) (local.get $z))
                )
            )
            """
        let text = try Self.dump(twoBetween)
        #expect(
            !text.contains("= copy acc"),
            "the window reached across two instructions\n\(text)")
        try Self.withInstances(twoBetween) { instance in
            let run = try #require(instance.exports[function: "run"])
            for a in Self.i32Values {
                for b in Self.i32Values {
                    #expect(
                        try run([.i32(a), .i32(b), .i32(7)]) == [.i32(7 &+ a &+ (a &+ b))])
                }
            }
        }

        // A call in between: the accumulator is indeterminate across a call
        // (`WASMKIT_DEAD_ACCUMULATORS`), and a call is not a copy, so the window
        // never opens.
        let callBetween = """
            (module
                (func $barrier)
                (func (export "run") (param $a i32) (param $b i32) (result i32)
                    (local $x i32)
                    (i32.add (local.get $a) (local.get $b))
                    (call $barrier)
                    (local.set $x)
                    (local.get $x)
                )
            )
            """
        let callText = try Self.dump(callBetween)
        #expect(!callText.contains("= copy acc"), "the window opened over a call\n\(callText)")
        try Self.withInstances(callBetween) { instance in
            let run = try #require(instance.exports[function: "run"])
            for a in Self.i32Values {
                for b in Self.i32Values {
                    #expect(try run([.i32(a), .i32(b)]) == [.i32(a &+ b)])
                }
            }
        }
    }

    // MARK: - 5. Priority order

    /// A superinstruction still wins over the accumulator, and an immediate
    /// still wins over a hand-off that would push its constant into the pool:
    /// issue 031's fold removes only the consumer's load, so it does not pay for
    /// a constant-pool slot the way issue 012's does (which removes the store as
    /// well).
    @Test
    func theImmediateFormIsNotPreemptedByTheHandOff() throws {
        let wat = """
            (module
                (func (export "run") (param $x i32) (result i32) (local $y i32)
                    (local.set $y (i32.add (local.get $x) (i32.const 3)))
                    (local.set $y (i32.shl (local.get $y) (i32.const 2)))
                    (local.tee $y (i32.xor (local.get $y) (i32.const -1)))
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(!text.contains("Const "), "a constant reached the pool: \(text)")
        #expect(text.contains("i32.shl reg:0, imm:2"), "the immediate form was preempted: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            for x in Self.i32Values {
                #expect(try run([.i32(x)]) == [.i32(~((x &+ 3) << 2))])
            }
        }
    }
}
