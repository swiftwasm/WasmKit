import Testing
import WAT

@_spi(OnlyForCLI) @testable import WasmKit

/// Tests for the fused integer compare + branch instructions
/// (`brIf{I32,I64}{Eq,Ne,LtS,LtU,GtS,GtU,LeS,LeU,GeS,GeU}`) and the
/// `i32.eqz` + `br_if` fusion in the translator.
@Suite
struct FusedCompareBranchTests {

    // MARK: - Helpers

    /// The comparison operators that have a fused compare+branch form.
    enum CmpOp: String, CaseIterable {
        case eq = "eq"
        case ne = "ne"
        case ltS = "lt_s"
        case ltU = "lt_u"
        case gtS = "gt_s"
        case gtU = "gt_u"
        case leS = "le_s"
        case leU = "le_u"
        case geS = "ge_s"
        case geU = "ge_u"

        /// The comparison that holds exactly when this one does not.
        /// This is the operator the translator must pick when fusing into a
        /// `br_if_not` (the landing-pad `br_if` path and `if`).
        var complement: CmpOp {
            switch self {
            case .eq: return .ne
            case .ne: return .eq
            case .ltS: return .geS
            case .geS: return .ltS
            case .ltU: return .geU
            case .geU: return .ltU
            case .gtS: return .leS
            case .leS: return .gtS
            case .gtU: return .leU
            case .leU: return .gtU
            }
        }

        func holds(_ a: UInt32, _ b: UInt32) -> Bool {
            let sa = Int32(bitPattern: a), sb = Int32(bitPattern: b)
            switch self {
            case .eq: return a == b
            case .ne: return a != b
            case .ltS: return sa < sb
            case .ltU: return a < b
            case .gtS: return sa > sb
            case .gtU: return a > b
            case .leS: return sa <= sb
            case .leU: return a <= b
            case .geS: return sa >= sb
            case .geU: return a >= b
            }
        }

        func holds(_ a: UInt64, _ b: UInt64) -> Bool {
            let sa = Int64(bitPattern: a), sb = Int64(bitPattern: b)
            switch self {
            case .eq: return a == b
            case .ne: return a != b
            case .ltS: return sa < sb
            case .ltU: return a < b
            case .gtS: return sa > sb
            case .gtU: return a > b
            case .leS: return sa <= sb
            case .leU: return a <= b
            case .geS: return sa >= sb
            case .geU: return a >= b
            }
        }
    }

    /// Boundary values: zero, one, signed max/min and all-ones (-1). These pin
    /// down the signed/unsigned distinction of every operator.
    static let i32Boundaries: [UInt32] = [0, 1, 0x7fff_ffff, 0x8000_0000, 0xffff_ffff, 42]
    static let i64Boundaries: [UInt64] = [
        0, 1, 0x7fff_ffff_ffff_ffff, 0x8000_0000_0000_0000, 0xffff_ffff_ffff_ffff,
        0x0000_0001_0000_0000, 42,
    ]

    /// Compiles `wat` and returns the textual instruction sequence dump.
    ///
    /// The dump is what `wasmkit-cli explore` prints, so it is the check that a
    /// fusion actually happened rather than merely producing the right answer.
    static func dump(_ wat: String) throws -> String {
        let module = try parseWasm(bytes: wat2wasm(wat))
        // `dumpFunctions` requires the token threading model; the integer
        // superinstructions are otherwise emitted only under direct threading,
        // so ask for them explicitly to see what the default engine compiles.
        var configuration = EngineConfiguration(threadingModel: .token)
        configuration.foldsIntegerOperationPairs = true
        // Likewise for the accumulator forms (issue 012).
        configuration.usesAccumulator = true
        // The accumulator forms of the loads and stores exist only for the
        // two-code-slot encoding (issue 015), which is likewise emitted under
        // direct threading only.
        configuration.emitsNarrowMemoryAccess = true
        let store = Store(engine: Engine(configuration: configuration))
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

    /// Instantiates `wat` under both threading models so both the
    /// direct-threaded handler and the token-threaded switch arm are exercised.
    static func withInstances(
        _ wat: String, _ body: (Instance) throws -> Void
    ) throws {
        for model in [EngineConfiguration.ThreadingModel.direct, .token] {
            let module = try parseWasm(bytes: wat2wasm(wat))
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: model)))
            try body(try module.instantiate(store: store))
        }
    }

    /// A module exercising both fusion sites for one comparison:
    /// `br_if` (fuses to the comparison itself) and `if` (fuses to its complement).
    static func cmpModule(_ type: String, _ op: CmpOp) -> String {
        """
        (module
            ;; `br_if` on a result-less block: the no-copy fast path, fused as-is.
            (func (export "brif") (param $a \(type)) (param $b \(type)) (result i32)
                (block
                    (br_if 0 (\(type).\(op.rawValue) (local.get $a) (local.get $b)))
                    (return (i32.const 0))
                )
                (i32.const 1)
            )
            ;; `if` emits `br_if_not`, so the fused form must be the complement.
            (func (export "iff") (param $a \(type)) (param $b \(type)) (result i32)
                (if (\(type).\(op.rawValue) (local.get $a) (local.get $b))
                    (then (return (i32.const 1)))
                )
                (i32.const 0)
            )
            ;; `br_if` out of a block with a result. The stack value is already
            ;; materialized so `preserveOnStack` emits nothing between the
            ;; comparison and the branch, and `copyOnBranch` finds it already in
            ;; the destination slot, so the landing pad is collapsed away again
            ;; (see `CollapsedBranchLandingPadTests`) and the fused branch keeps
            ;; the original operator.
            (func (export "brifcopy") (param $a \(type)) (param $b \(type)) (result i32)
                (block (result i32)
                    (i32.add (i32.const 1) (i32.const 0))
                    (br_if 0 (\(type).\(op.rawValue) (local.get $a) (local.get $b)))
                    (drop)
                    (i32.const 0)
                )
            )
        )
        """
    }

    // MARK: - Fused i32 comparisons

    @Test(arguments: CmpOp.allCases)
    func fuseI32(_ op: CmpOp) throws {
        let wat = Self.cmpModule("i32", op)

        let text = try Self.dump(wat)
        #expect(text.contains("br_if.i32.\(op.rawValue) "), "not fused for br_if: \(text)")
        #expect(text.contains("br_if.i32.\(op.complement.rawValue) "), "not fused for if: \(text)")
        // The standalone comparison must be gone entirely.
        #expect(!text.contains("= i32.\(op.rawValue) "), "comparison survived: \(text)")

        try Self.withInstances(wat) { instance in
            let brif = try #require(instance.exports[function: "brif"])
            let iff = try #require(instance.exports[function: "iff"])
            let brifcopy = try #require(instance.exports[function: "brifcopy"])
            for a in Self.i32Boundaries {
                for b in Self.i32Boundaries {
                    let expected: Value = .i32(op.holds(a, b) ? 1 : 0)
                    let args: [Value] = [.i32(a), .i32(b)]
                    #expect(try brif(args) == [expected], "br_if i32.\(op.rawValue) \(a), \(b)")
                    #expect(try iff(args) == [expected], "if i32.\(op.rawValue) \(a), \(b)")
                    #expect(try brifcopy(args) == [expected], "br_if(copy) i32.\(op.rawValue) \(a), \(b)")
                }
            }
        }
    }

    // MARK: - Fused i64 comparisons

    @Test(arguments: CmpOp.allCases)
    func fuseI64(_ op: CmpOp) throws {
        let wat = Self.cmpModule("i64", op)

        let text = try Self.dump(wat)
        #expect(text.contains("br_if.i64.\(op.rawValue) "), "not fused for br_if: \(text)")
        #expect(text.contains("br_if.i64.\(op.complement.rawValue) "), "not fused for if: \(text)")
        #expect(!text.contains("= i64.\(op.rawValue) "), "comparison survived: \(text)")

        try Self.withInstances(wat) { instance in
            let brif = try #require(instance.exports[function: "brif"])
            let iff = try #require(instance.exports[function: "iff"])
            let brifcopy = try #require(instance.exports[function: "brifcopy"])
            for a in Self.i64Boundaries {
                for b in Self.i64Boundaries {
                    let expected: Value = .i32(op.holds(a, b) ? 1 : 0)
                    let args: [Value] = [.i64(a), .i64(b)]
                    #expect(try brif(args) == [expected], "br_if i64.\(op.rawValue) \(a), \(b)")
                    #expect(try iff(args) == [expected], "if i64.\(op.rawValue) \(a), \(b)")
                    #expect(try brifcopy(args) == [expected], "br_if(copy) i64.\(op.rawValue) \(a), \(b)")
                }
            }
        }
    }

    // MARK: - i32.eqz fusion

    @Test
    func fuseI32Eqz() throws {
        let wat = """
            (module
                ;; eqz + br_if  =>  br_if_not on the eqz input
                (func (export "brif") (param $a i32) (result i32)
                    (block
                        (br_if 0 (i32.eqz (local.get $a)))
                        (return (i32.const 0))
                    )
                    (i32.const 1)
                )
                ;; eqz + br_if_not  =>  br_if on the eqz input
                (func (export "iff") (param $a i32) (result i32)
                    (if (i32.eqz (local.get $a)) (then (return (i32.const 1))))
                    (i32.const 0)
                )
            )
            """

        let text = try Self.dump(wat)
        #expect(!text.contains("i32.eqz"), "eqz survived: \(text)")
        #expect(text.contains("br_if_not reg:-4"), "eqz+br_if not folded: \(text)")
        #expect(text.contains("br_if reg:-4"), "eqz+br_if_not not folded: \(text)")

        try Self.withInstances(wat) { instance in
            let brif = try #require(instance.exports[function: "brif"])
            let iff = try #require(instance.exports[function: "iff"])
            for a in Self.i32Boundaries {
                let expected: Value = .i32(a == 0 ? 1 : 0)
                #expect(try brif([.i32(a)]) == [expected], "eqz br_if \(a)")
                #expect(try iff([.i32(a)]) == [expected], "eqz if \(a)")
            }
        }
    }

    // MARK: - Cases that must NOT fuse

    /// A comparison whose result is stored into a local is not dead after the
    /// branch, so it must keep its own instruction.
    @Test
    func compareStoredInLocalIsNotFused() throws {
        let wat = """
            (module
                (func (export "f") (param $a i32) (param $b i32) (result i32) (local $c i32)
                    (local.set $c (i32.lt_u (local.get $a) (local.get $b)))
                    (block
                        (br_if 0 (local.get $c))
                        (return (i32.mul (local.get $c) (i32.const 10)))
                    )
                    ;; branch taken: $c must still hold the comparison result
                    (i32.add (local.get $c) (i32.const 1))
                )
            )
            """

        let text = try Self.dump(wat)
        #expect(text.contains("i32.lt_u"), "comparison disappeared: \(text)")
        #expect(!text.contains("br_if.i32"), "unexpectedly fused: \(text)")

        try Self.withInstances(wat) { instance in
            let f = try #require(instance.exports[function: "f"])
            // 1 < 2 -> $c == 1 -> branch taken -> $c + 1 == 2
            #expect(try f([.i32(1), .i32(2)]) == [.i32(2)])
            // 2 < 1 is false -> $c == 0 -> fall through -> $c * 10 == 0
            #expect(try f([.i32(2), .i32(1)]) == [.i32(0)])
        }
    }

    // MARK: - Fused float comparisons

    /// The float comparison operators, with the opcode each (operator, branch
    /// polarity) pair must fuse to.
    ///
    /// There is deliberately no `complement` here: NaN makes both `a < b` and
    /// `a >= b` false, so the `br_if_not` form of a float comparison is a
    /// *different opcode*, not a flipped operator. `gt`/`ge` fuse to `lt`/`le`
    /// with the operands swapped, and `eq`/`ne` are each other's exact
    /// complement even under NaN.
    enum FCmpOp: String, CaseIterable {
        case eq, ne, lt, gt, le, ge

        /// Disassembler spelling of the opcode `br_if <cmp>` must fuse to.
        func brIfOpcode(_ type: String) -> String {
            switch self {
            case .eq: return "br_if.\(type).eq"
            case .ne: return "br_if.\(type).ne"
            case .lt, .gt: return "br_if.\(type).lt"
            case .le, .ge: return "br_if.\(type).le"
            }
        }
        /// The same for `if` / a landing-pad `br_if`, which branch on the
        /// *false* side.
        func ifOpcode(_ type: String) -> String {
            switch self {
            case .eq: return "br_if.\(type).ne"
            case .ne: return "br_if.\(type).eq"
            case .lt, .gt: return "br_if.not.\(type).lt"
            case .le, .ge: return "br_if.not.\(type).le"
            }
        }
        /// How the standalone (unfused) comparison prints, e.g. `f64Gt(`.
        func standaloneInstruction(_ type: String) -> String {
            "\(type)\(rawValue.prefix(1).uppercased())\(rawValue.dropFirst())("
        }

        func holds<T: BinaryFloatingPoint>(_ a: T, _ b: T) -> Bool {
            switch self {
            case .eq: return a == b
            case .ne: return a != b
            case .lt: return a < b
            case .gt: return a > b
            case .le: return a <= b
            case .ge: return a >= b
            }
        }
    }

    /// NaN in either or both operands, both signed zeroes, both infinities,
    /// the smallest denormals and a couple of ordinary values.
    static let f32Values: [Float32] = [
        .nan, -Float32.nan, 0, -0.0, 1, -1, .infinity, -.infinity,
        Float32(bitPattern: 1),  // smallest positive denormal
        -Float32(bitPattern: 1),
        .greatestFiniteMagnitude,
    ]
    static let f64Values: [Float64] = [
        .nan, -Float64.nan, 0, -0.0, 1, -1, .infinity, -.infinity,
        Float64(bitPattern: 1),  // smallest positive denormal
        -Float64(bitPattern: 1),
        .greatestFiniteMagnitude,
    ]

    /// The same three fusion sites as ``cmpModule``, plus the `i32.eqz` chain
    /// LLVM emits for a `while` whose exit test is a float comparison
    /// (mandelbrot's second unrolled escape check is exactly this shape).
    static func fcmpModule(_ type: String, _ op: FCmpOp) -> String {
        """
        (module
            (func (export "brif") (param $a \(type)) (param $b \(type)) (result i32)
                (block
                    (br_if 0 (\(type).\(op.rawValue) (local.get $a) (local.get $b)))
                    (return (i32.const 0))
                )
                (i32.const 1)
            )
            (func (export "iff") (param $a \(type)) (param $b \(type)) (result i32)
                (if (\(type).\(op.rawValue) (local.get $a) (local.get $b))
                    (then (return (i32.const 1)))
                )
                (i32.const 0)
            )
            (func (export "brifcopy") (param $a \(type)) (param $b \(type)) (result i32)
                (block (result i32)
                    (i32.add (i32.const 1) (i32.const 0))
                    (br_if 0 (\(type).\(op.rawValue) (local.get $a) (local.get $b)))
                    (drop)
                    (i32.const 0)
                )
            )
            ;; `<cmp>; i32.eqz; if`: the pair is one condition with the polarity
            ;; flipped, so both instructions must disappear.
            (func (export "eqzif") (param $a \(type)) (param $b \(type)) (result i32)
                (if (i32.eqz (\(type).\(op.rawValue) (local.get $a) (local.get $b)))
                    (then (return (i32.const 1)))
                )
                (i32.const 0)
            )
        )
        """
    }

    /// Every fused float branch, in both polarities, against the meaning of the
    /// comparison it replaces: NaN in the left operand, the right operand and
    /// both; signed zeroes; infinities; denormals.
    private static func checkFloatFusion(
        _ type: String, _ op: FCmpOp,
        _ values: [some BinaryFloatingPoint], _ makeValue: (Double) -> Value
    ) throws {
        let wat = fcmpModule(type, op)
        let text = try dump(wat)
        #expect(text.contains(op.brIfOpcode(type) + " "), "not fused for br_if: \(text)")
        #expect(text.contains(op.ifOpcode(type) + " "), "not fused for if: \(text)")
        #expect(!text.contains(op.standaloneInstruction(type)), "comparison survived: \(text)")
        #expect(!text.contains("i32Eqz("), "i32.eqz survived: \(text)")

        try withInstances(wat) { instance in
            let brif = try #require(instance.exports[function: "brif"])
            let iff = try #require(instance.exports[function: "iff"])
            let brifcopy = try #require(instance.exports[function: "brifcopy"])
            let eqzif = try #require(instance.exports[function: "eqzif"])
            for a in values {
                for b in values {
                    let held = op.holds(a, b)
                    let args: [Value] = [makeValue(Double(a)), makeValue(Double(b))]
                    let label = "\(type).\(op.rawValue) \(a), \(b)"
                    #expect(try brif(args) == [.i32(held ? 1 : 0)], "br_if \(label)")
                    #expect(try iff(args) == [.i32(held ? 1 : 0)], "if \(label)")
                    #expect(try brifcopy(args) == [.i32(held ? 1 : 0)], "br_if(copy) \(label)")
                    #expect(try eqzif(args) == [.i32(held ? 0 : 1)], "eqz+if \(label)")
                }
            }
        }
    }

    @Test(arguments: FCmpOp.allCases)
    func fuseF32(_ op: FCmpOp) throws {
        // `Double(_: Float32)` is exact and NaN-preserving for the sign bit,
        // which is all these values need.
        try Self.checkFloatFusion("f32", op, Self.f32Values) { .f32(Float32($0).bitPattern) }
    }

    @Test(arguments: FCmpOp.allCases)
    func fuseF64(_ op: FCmpOp) throws {
        try Self.checkFloatFusion("f64", op, Self.f64Values) { .f64($0.bitPattern) }
    }

    /// `gt`/`ge` really do swap the operands rather than merely being
    /// relabelled: the dump must name the registers in the other order.
    @Test
    func floatGtFusesToLtWithSwappedOperands() throws {
        let text = try Self.dump(
            """
            (module
                (func (export "f") (param $a f64) (param $b f64) (result i32)
                    (block
                        (br_if 0 (f64.gt (local.get $a) (local.get $b)))
                        (return (i32.const 0))
                    )
                    (i32.const 1)
                )
            )
            """)
        // $a is reg:-5 (the result slot doubles as param 0), $b is reg:-4.
        #expect(text.contains("br_if.f64.lt reg:-4, reg:-5,"), "operands not swapped: \(text)")
    }

    /// `<cmp>; i32.eqz; br_if` folds both instructions into one fused branch of
    /// the opposite polarity, for integers as well as floats.
    @Test
    func integerCompareThroughEqzFusesWithFlippedPolarity() throws {
        let wat = """
            (module
                (func (export "f") (param $a i32) (param $b i32) (result i32)
                    (block
                        (br_if 0 (i32.eqz (i32.lt_u (local.get $a) (local.get $b))))
                        (return (i32.const 0))
                    )
                    (i32.const 1)
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("br_if.i32.ge_u "), "not fused: \(text)")
        #expect(!text.contains("i32Eqz("), "i32.eqz survived: \(text)")
        #expect(!text.contains("= i32.lt_u "), "comparison survived: \(text)")

        try Self.withInstances(wat) { instance in
            let f = try #require(instance.exports[function: "f"])
            #expect(try f([.i32(1), .i32(2)]) == [.i32(0)])
            #expect(try f([.i32(2), .i32(1)]) == [.i32(1)])
            #expect(try f([.i32(2), .i32(2)]) == [.i32(1)])
        }
    }

    /// An `i32.eqz` whose result is *not* consumed by a branch must still
    /// materialize the boolean.
    @Test
    func eqzOfComparisonWithoutABranchStillProducesAValue() throws {
        let wat = """
            (module
                (func (export "f") (param $a f64) (param $b f64) (result i32)
                    (i32.eqz (f64.lt (local.get $a) (local.get $b)))
                )
            )
            """
        try Self.withInstances(wat) { instance in
            let f = try #require(instance.exports[function: "f"])
            #expect(try f([.f64(Float64(1).bitPattern), .f64(Float64(2).bitPattern)]) == [.i32(0)])
            #expect(try f([.f64(Float64(2).bitPattern), .f64(Float64(1).bitPattern)]) == [.i32(1)])
            #expect(try f([.f64(Float64.nan.bitPattern), .f64(Float64(1).bitPattern)]) == [.i32(1)])
        }
    }

    /// A block boundary between the comparison and the branch pins a label at
    /// the comparison's end. Fusing would move that label, so it must not happen.
    @Test
    func labelBetweenCompareAndBranchIsNotFused() throws {
        let wat = """
            (module
                (func (export "f") (param $a i32) (param $b i32) (result i32)
                    (block $out
                        (i32.lt_u (local.get $a) (local.get $b))
                        (block)  ;; pins a label right after the comparison
                        (br_if $out)
                        (return (i32.const 0))
                    )
                    (i32.const 1)
                )
            )
            """

        let text = try Self.dump(wat)
        #expect(text.contains("i32.lt_u"), "comparison disappeared: \(text)")

        try Self.withInstances(wat) { instance in
            let f = try #require(instance.exports[function: "f"])
            #expect(try f([.i32(1), .i32(2)]) == [.i32(1)])
            #expect(try f([.i32(2), .i32(1)]) == [.i32(0)])
        }
    }

    // MARK: - Loop back-edge

    /// The shape the optimization exists for: a counting loop whose back-edge
    /// is a fused compare+branch with a negative offset.
    @Test
    func fusedBackwardBranchInLoop() throws {
        let wat = """
            (module
                (func (export "count") (param $n i32) (result i32) (local $i i32) (local $sum i32)
                    (loop $loop
                        (local.set $sum (i32.add (local.get $sum) (local.get $i)))
                        (local.set $i (i32.add (local.get $i) (i32.const 1)))
                        (br_if $loop (i32.lt_u (local.get $i) (local.get $n)))
                    )
                    (local.get $sum)
                )
            )
            """

        let text = try Self.dump(wat)
        #expect(text.contains("br_if.i32.lt_u"), "loop back-edge not fused: \(text)")

        try Self.withInstances(wat) { instance in
            let count = try #require(instance.exports[function: "count"])
            // The loop body always runs at least once.
            #expect(try count([.i32(0)]) == [.i32(0)])
            #expect(try count([.i32(1)]) == [.i32(0)])
            #expect(try count([.i32(5)]) == [.i32(0 + 1 + 2 + 3 + 4)])
            #expect(try count([.i32(100)]) == [.i32(4950)])
        }
    }
}
