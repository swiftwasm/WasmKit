import Testing
import WAT

@_spi(OnlyForCLI) @testable import WasmKit

/// Tests for the immediate-operand integer instructions
/// (`i32AddImm`, `i64AndImm`, `i32LtUImm`, ...), the fused
/// compare-against-a-constant branches (`brIf{I32,I64}{Eq,Ne,...}Imm`), the
/// `x - c` -> `x + (-c)` canonicalisation, and the lazy constant pool they make
/// possible.
@Suite
struct ImmediateOperandTests {

    // MARK: - Helpers

    /// Compiles `wat` and returns the textual instruction sequence dump, which
    /// is what proves an immediate form was actually chosen rather than merely
    /// that the answer is right.
    /// The token-threaded configuration the disassembler needs, with the
    /// immediate-operand forms -- and the two families they have to cooperate
    /// with -- forced on.
    ///
    /// The translator emits all three only under direct threading (they cost
    /// more than they save in the token-threaded dispatch switch), but the
    /// disassembler only runs on a token-threaded instruction sequence, so the
    /// tests turn them back on explicitly. This also means the token-threaded
    /// arm of every new handler is executed by `withInstances` below.
    static var tokenForcingImmediates: EngineConfiguration {
        var configuration = EngineConfiguration(threadingModel: .token)
        configuration.emitsImmediateOperands = true
        configuration.foldsIntegerOperationPairs = true
        configuration.usesAccumulator = true
        return configuration
    }

    static func dump(_ wat: String) throws -> String {
        let module = try parseWasm(bytes: wat2wasm(wat))
        // `dumpFunctions` requires the token threading model.
        let store = Store(engine: Engine(configuration: Self.tokenForcingImmediates))
        let instance = try module.instantiate(store: store)
        var out = ""
        try instance.dumpFunctions(to: &out, module: module)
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

    /// Instantiates `wat` under both threading models, so both the
    /// direct-threaded handler and the token-threaded switch arm run.
    static func withInstances(_ wat: String, _ body: (Instance) throws -> Void) throws {
        // Direct threading emits the immediate forms on its own; token
        // threading needs the override, so that both threading models really
        // execute the new opcodes rather than the register-register ones.
        for configuration in [EngineConfiguration(threadingModel: .direct), Self.tokenForcingImmediates] {
            let module = try parseWasm(bytes: wat2wasm(wat))
            let store = Store(engine: Engine(configuration: configuration))
            try body(try module.instantiate(store: store))
        }
    }

    /// Runs `wat` under a plain token-threaded engine, i.e. the configuration
    /// that must keep emitting the register-register forms.
    static func withTokenDefaultInstance(_ wat: String, _ body: (Instance) throws -> Void) throws {
        let module = try parseWasm(bytes: wat2wasm(wat))
        let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: .token)))
        try body(try module.instantiate(store: store))
    }

    /// The disassembly a *default* token-threaded engine produces.
    static func dumpTokenDefault(_ wat: String) throws -> String {
        let module = try parseWasm(bytes: wat2wasm(wat))
        let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: .token)))
        let instance = try module.instantiate(store: store)
        var out = ""
        try instance.dumpFunctions(to: &out, module: module)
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

    /// The integer binary operations that have an immediate-operand form.
    enum BinOp: String, CaseIterable {
        case add, sub, mul, and, or, xor, shl
        case shrS = "shr_s"
        case shrU = "shr_u"
        case rotl, rotr

        /// The opcode the *immediate* form prints as. `sub` has none: `x - c`
        /// is canonicalised to `x + (-c)`.
        var immediateOpcode: String { self == .sub ? "add" : rawValue }

        func apply(_ a: UInt32, _ b: UInt32) -> UInt32 {
            let shift = b % 32
            switch self {
            case .add: return a &+ b
            case .sub: return a &- b
            case .mul: return a &* b
            case .and: return a & b
            case .or: return a | b
            case .xor: return a ^ b
            case .shl: return a << shift
            case .shrS: return UInt32(bitPattern: Int32(bitPattern: a) >> Int32(shift))
            case .shrU: return a >> shift
            case .rotl: return shift == 0 ? a : (a << shift) | (a >> (32 - shift))
            case .rotr: return shift == 0 ? a : (a >> shift) | (a << (32 - shift))
            }
        }

        func apply(_ a: UInt64, _ b: UInt64) -> UInt64 {
            let shift = b % 64
            switch self {
            case .add: return a &+ b
            case .sub: return a &- b
            case .mul: return a &* b
            case .and: return a & b
            case .or: return a | b
            case .xor: return a ^ b
            case .shl: return a << shift
            case .shrS: return UInt64(bitPattern: Int64(bitPattern: a) >> Int64(shift))
            case .shrU: return a >> shift
            case .rotl: return shift == 0 ? a : (a << shift) | (a >> (64 - shift))
            case .rotr: return shift == 0 ? a : (a >> shift) | (a << (64 - shift))
            }
        }
    }

    /// The comparison operators, all of which have an immediate form.
    enum CmpOp: String, CaseIterable {
        case eq, ne
        case ltS = "lt_s"
        case ltU = "lt_u"
        case gtS = "gt_s"
        case gtU = "gt_u"
        case leS = "le_s"
        case leU = "le_u"
        case geS = "ge_s"
        case geU = "ge_u"

        /// The comparison the translator must emit for a `br_if_not` / `if`.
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

    /// Constants that pin down every edge of the 32-bit immediate encoding, plus
    /// shift amounts at and beyond the operand width.
    static let i32Constants: [UInt32] = [
        0, 1, 0xffff_ffff, 0x8000_0000, 0x7fff_ffff, 31, 32, 33, 63, 7,
    ]
    /// The same for `i64`, extended with constants that do **not** survive the
    /// sign-extended 32-bit immediate and therefore have to fall back to the
    /// constant pool.
    static let i64Constants: [UInt64] = [
        0, 1, 0xffff_ffff_ffff_ffff, 0xffff_ffff_8000_0000, 0x7fff_ffff, 63, 64, 65, 7,
        // Do not fit: the low 32 bits do not sign-extend back to the value.
        0x0000_0000_8000_0000, 0x0000_0001_0000_0000, 0x0000_0000_ffff_ffff,
        0x7fff_ffff_ffff_ffff, 0x8000_0000_0000_0000,
    ]

    static let i32Values: [UInt32] = [0, 1, 0xffff_ffff, 0x8000_0000, 0x7fff_ffff, 42, 0x1234_5678]
    static let i64Values: [UInt64] = [
        0, 1, 0xffff_ffff_ffff_ffff, 0x8000_0000_0000_0000, 0x7fff_ffff_ffff_ffff,
        0x0000_0001_0000_0000, 42,
    ]

    /// Whether `raw` fits the sign-extended 32-bit immediate field, i.e. whether
    /// the translator is expected to pick the immediate form for an `i64`
    /// operand.
    static func fitsImmediate(_ raw: UInt64) -> Bool {
        UInt64(bitPattern: Int64(Int32(bitPattern: UInt32(truncatingIfNeeded: raw)))) == raw
    }

    // MARK: - Arithmetic against the register-register form

    /// Every `i32` immediate-operand arithmetic instruction against the plain
    /// two-operand form, on boundary constants and boundary inputs.
    @Test(arguments: BinOp.allCases)
    func immediateArithmeticI32(_ op: BinOp) throws {
        var functions = ""
        for (i, c) in Self.i32Constants.enumerated() {
            functions += """
                    (func (export "imm\(i)") (param $x i32) (result i32)
                        (i32.\(op.rawValue) (local.get $x) (i32.const \(Int32(bitPattern: c)))))

                """
        }
        let wat = """
            (module
            \(functions)    (func (export "reg") (param $x i32) (param $y i32) (result i32)
                    (i32.\(op.rawValue) (local.get $x) (local.get $y)))
            )
            """

        let text = try Self.dump(wat)
        // Every constant is representable as an `i32` immediate, so no
        // constant-pool slot may be left in any of the `imm*` functions.
        #expect(
            text.contains("= i32.\(op.immediateOpcode) reg:-4, imm:"),
            "no immediate form emitted: \(text)")
        #expect(!text.contains("Const "), "constant pool not empty: \(text)")

        try Self.withInstances(wat) { instance in
            let reg = try #require(instance.exports[function: "reg"])
            for (i, c) in Self.i32Constants.enumerated() {
                let imm = try #require(instance.exports[function: "imm\(i)"])
                for x in Self.i32Values {
                    let expected = Value.i32(op.apply(x, c))
                    #expect(try imm([.i32(x)]) == [expected], "i32.\(op.rawValue) \(x), \(c)")
                    #expect(
                        try reg([.i32(x), .i32(c)]) == [expected],
                        "reference i32.\(op.rawValue) \(x), \(c)")
                }
            }
        }
    }

    /// The same for `i64`, including the constants that do not fit the
    /// sign-extended immediate and must fall back to the constant pool.
    @Test(arguments: BinOp.allCases)
    func immediateArithmeticI64(_ op: BinOp) throws {
        var functions = ""
        for (i, c) in Self.i64Constants.enumerated() {
            functions += """
                    (func (export "imm\(i)") (param $x i64) (result i64)
                        (i64.\(op.rawValue) (local.get $x) (i64.const \(Int64(bitPattern: c)))))

                """
        }
        let wat = """
            (module
            \(functions)    (func (export "reg") (param $x i64) (param $y i64) (result i64)
                    (i64.\(op.rawValue) (local.get $x) (local.get $y)))
            )
            """

        let text = try Self.dump(wat)
        #expect(
            text.contains("= i64.\(op.immediateOpcode) reg:-4, imm:"),
            "no immediate form emitted: \(text)")
        // At least one constant does not fit, so the register form and a
        // constant-pool slot both have to survive somewhere in the module.
        #expect(text.contains("Const "), "expected a constant-pool fallback: \(text)")

        try Self.withInstances(wat) { instance in
            let reg = try #require(instance.exports[function: "reg"])
            for (i, c) in Self.i64Constants.enumerated() {
                let imm = try #require(instance.exports[function: "imm\(i)"])
                for x in Self.i64Values {
                    let expected = Value.i64(op.apply(x, c))
                    #expect(try imm([.i64(x)]) == [expected], "i64.\(op.rawValue) \(x), \(c)")
                    #expect(
                        try reg([.i64(x), .i64(c)]) == [expected],
                        "reference i64.\(op.rawValue) \(x), \(c)")
                }
            }
        }
    }

    /// A constant that does not survive the sign-extended 32-bit immediate keeps
    /// the register-register instruction, and one that does never reaches the
    /// pool.
    @Test
    func i64ImmediateFallbackIsChosenPerConstant() throws {
        let wat = """
            (module
                ;; -1 sign-extends from 32 bits: immediate.
                (func (export "fits") (param $x i64) (result i64)
                    (i64.and (local.get $x) (i64.const -1)))
                ;; 0x1_0000_0000 does not: constant pool.
                (func (export "wide") (param $x i64) (result i64)
                    (i64.and (local.get $x) (i64.const 0x1_0000_0000)))
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("i64.and reg:-4, imm:-1"), "fitting constant not inlined: \(text)")
        #expect(text.contains("i64.and reg:-4, reg:0"), "wide constant not in the pool: \(text)")
        #expect(text.contains("Const 0 = UntypedValue(storage: 4294967296)"), "\(text)")

        try Self.withInstances(wat) { instance in
            let fits = try #require(instance.exports[function: "fits"])
            let wide = try #require(instance.exports[function: "wide"])
            for x in Self.i64Values {
                #expect(try fits([.i64(x)]) == [.i64(x & UInt64.max)])
                #expect(try wide([.i64(x)]) == [.i64(x & 0x1_0000_0000)])
            }
        }
    }

    // MARK: - `x - c` canonicalisation

    /// `x - c` is emitted as `x + (-c)`; there is no `*SubImm` opcode.
    ///
    /// `Int32.min` is the interesting case: negating it overflows a signed
    /// 32-bit value, but the rewrite is done on the wrapping unsigned bit
    /// pattern, where `x - 0x8000_0000` and `x + 0x8000_0000` are the same
    /// value. For `i64` it goes the other way: `0x8000_0000` is *not* encodable
    /// as a sign-extended immediate, but its negation is, so `x - 0x8000_0000`
    /// still gets an immediate.
    @Test
    func subtractionBecomesAdditionOfTheNegatedConstant() throws {
        let wat = """
            (module
                (func (export "i32min") (param $x i32) (result i32)
                    (i32.sub (local.get $x) (i32.const -2147483648)))
                (func (export "i32one") (param $x i32) (result i32)
                    (i32.sub (local.get $x) (i32.const 1)))
                (func (export "i64min32") (param $x i64) (result i64)
                    (i64.sub (local.get $x) (i64.const 2147483648)))
                (func (export "i64wide") (param $x i64) (result i64)
                    (i64.sub (local.get $x) (i64.const 0x1_0000_0000)))
            )
            """
        let text = try Self.dump(wat)
        #expect(!text.contains("i32.sub"), "i32.sub survived: \(text)")
        #expect(text.contains("i32.add reg:-4, imm:-2147483648"), "\(text)")
        #expect(text.contains("i32.add reg:-4, imm:-1"), "\(text)")
        // `2147483648` itself does not fit an Int32, but `-2147483648` does.
        #expect(text.contains("i64.add reg:-4, imm:-2147483648"), "\(text)")
        // Neither `0x1_0000_0000` nor its negation fits: the register form stays.
        #expect(text.contains("i64.sub reg:-4, reg:0"), "\(text)")

        try Self.withInstances(wat) { instance in
            let i32min = try #require(instance.exports[function: "i32min"])
            let i32one = try #require(instance.exports[function: "i32one"])
            let i64min32 = try #require(instance.exports[function: "i64min32"])
            let i64wide = try #require(instance.exports[function: "i64wide"])
            for x in Self.i32Values {
                #expect(try i32min([.i32(x)]) == [.i32(x &- 0x8000_0000)])
                #expect(try i32one([.i32(x)]) == [.i32(x &- 1)])
            }
            for x in Self.i64Values {
                #expect(try i64min32([.i64(x)]) == [.i64(x &- 0x8000_0000)])
                #expect(try i64wide([.i64(x)]) == [.i64(x &- 0x1_0000_0000)])
            }
        }
    }

    /// A constant *left* operand reaches the immediate position only when the
    /// operation commutes; `c - x` and `c << x` keep the register form.
    @Test
    func constantLeftOperandOnlyMovesForCommutativeOperations() throws {
        let wat = """
            (module
                (func (export "addrev") (param $x i32) (result i32)
                    (i32.add (i32.const 7) (local.get $x)))
                (func (export "subrev") (param $x i32) (result i32)
                    (i32.sub (i32.const 7) (local.get $x)))
                (func (export "shlrev") (param $x i32) (result i32)
                    (i32.shl (i32.const 7) (local.get $x)))
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("i32.add reg:-4, imm:7"), "commutative swap missing: \(text)")
        #expect(text.contains("i32.sub reg:0, reg:-4"), "c - x unexpectedly rewritten: \(text)")
        #expect(text.contains("i32.shl reg:0, reg:-4"), "c << x unexpectedly rewritten: \(text)")

        try Self.withInstances(wat) { instance in
            let addrev = try #require(instance.exports[function: "addrev"])
            let subrev = try #require(instance.exports[function: "subrev"])
            let shlrev = try #require(instance.exports[function: "shlrev"])
            for x in Self.i32Values {
                #expect(try addrev([.i32(x)]) == [.i32(7 &+ x)])
                #expect(try subrev([.i32(x)]) == [.i32(7 &- x)])
                #expect(try shlrev([.i32(x)]) == [.i32(7 << (x % 32))])
            }
        }
    }

    // MARK: - Comparisons with an immediate

    /// The standalone `<cmp>Imm` instructions, used when the boolean is not
    /// consumed by a branch.
    @Test(arguments: CmpOp.allCases)
    func immediateComparisonI32(_ op: CmpOp) throws {
        var functions = ""
        for (i, c) in Self.i32Constants.enumerated() {
            functions += """
                    (func (export "imm\(i)") (param $x i32) (result i32)
                        ;; `i32.add ... 0` keeps the boolean out of a branch, so
                        ;; the standalone comparison instruction survives.
                        (i32.add (i32.\(op.rawValue) (local.get $x) (i32.const \(Int32(bitPattern: c)))) (i32.const 0)))

                """
        }
        let wat = "(module\n\(functions))"
        let text = try Self.dump(wat)
        #expect(text.contains("= i32.\(op.rawValue) reg:-4, imm:"), "no immediate compare: \(text)")
        #expect(!text.contains("Const "), "constant pool not empty: \(text)")

        try Self.withInstances(wat) { instance in
            for (i, c) in Self.i32Constants.enumerated() {
                let imm = try #require(instance.exports[function: "imm\(i)"])
                for x in Self.i32Values {
                    let expected = Value.i32(op.holds(x, c) ? 1 : 0)
                    #expect(try imm([.i32(x)]) == [expected], "i32.\(op.rawValue) \(x), \(c)")
                }
            }
        }
    }

    /// A constant on the *left* of a comparison is reached by exchanging the
    /// operands and the predicate (`c < x` becomes `x > c`).
    @Test
    func comparisonWithConstantOnTheLeftSwapsThePredicate() throws {
        let wat = """
            (module
                (func (export "f") (param $x i32) (result i32)
                    (i32.add (i32.lt_u (i32.const 7) (local.get $x)) (i32.const 0)))
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("i32.gt_u reg:-4, imm:7"), "predicate not swapped: \(text)")

        try Self.withInstances(wat) { instance in
            let f = try #require(instance.exports[function: "f"])
            for x in Self.i32Values {
                #expect(try f([.i32(x)]) == [.i32(7 < x ? 1 : 0)])
            }
        }
    }

    // MARK: - Fused compare-with-a-constant branches

    /// A module exercising both branch polarities of one comparison against a
    /// constant.
    static func fusedModule(_ type: String, _ op: CmpOp, _ constant: String) -> String {
        """
        (module
            (func (export "brif") (param $a \(type)) (result i32)
                (block
                    (br_if 0 (\(type).\(op.rawValue) (local.get $a) (\(type).const \(constant))))
                    (return (i32.const 0))
                )
                (i32.const 1)
            )
            (func (export "iff") (param $a \(type)) (result i32)
                (if (\(type).\(op.rawValue) (local.get $a) (\(type).const \(constant)))
                    (then (return (i32.const 1)))
                )
                (i32.const 0)
            )
        )
        """
    }

    @Test(arguments: CmpOp.allCases)
    func fusedImmediateBranchI32(_ op: CmpOp) throws {
        for c in Self.i32Constants {
            let wat = Self.fusedModule("i32", op, "\(Int32(bitPattern: c))")
            let text = try Self.dump(wat)
            #expect(
                text.contains("br_if.i32.\(op.rawValue) reg:-4, imm:"), "not fused: \(text)")
            #expect(
                text.contains("br_if.i32.\(op.complement.rawValue) reg:-4, imm:"),
                "if not fused to the complement: \(text)")
            #expect(!text.contains("= i32.\(op.rawValue) "), "comparison survived: \(text)")
            // (No constant-pool assertion here: the `0`/`1` these functions
            // return live in the pool, and two of the comparands *are* 0 and 1.
            // `constantsUsedOnlyAsImmediatesLeaveThePoolEmpty` covers the pool.)

            try Self.withInstances(wat) { instance in
                let brif = try #require(instance.exports[function: "brif"])
                let iff = try #require(instance.exports[function: "iff"])
                for a in Self.i32Values {
                    let expected = Value.i32(op.holds(a, c) ? 1 : 0)
                    #expect(try brif([.i32(a)]) == [expected], "br_if i32.\(op.rawValue) \(a), \(c)")
                    #expect(try iff([.i32(a)]) == [expected], "if i32.\(op.rawValue) \(a), \(c)")
                }
            }
        }
    }

    @Test(arguments: CmpOp.allCases)
    func fusedImmediateBranchI64(_ op: CmpOp) throws {
        for c in Self.i64Constants {
            let wat = Self.fusedModule("i64", op, "\(Int64(bitPattern: c))")
            let text = try Self.dump(wat)
            if Self.fitsImmediate(c) {
                #expect(
                    text.contains("br_if.i64.\(op.rawValue) reg:-4, imm:"),
                    "not fused for \(c): \(text)")
            } else {
                // The constant needs a pool slot, so the register-register
                // fused branch is used instead.
                #expect(
                    text.contains("br_if.i64.\(op.rawValue) reg:-4, reg:"),
                    "not fused for \(c): \(text)")
            }
            #expect(!text.contains("= i64.\(op.rawValue) "), "comparison survived: \(text)")

            try Self.withInstances(wat) { instance in
                let brif = try #require(instance.exports[function: "brif"])
                let iff = try #require(instance.exports[function: "iff"])
                for a in Self.i64Values {
                    let expected = Value.i32(op.holds(a, c) ? 1 : 0)
                    #expect(try brif([.i64(a)]) == [expected], "br_if i64.\(op.rawValue) \(a), \(c)")
                    #expect(try iff([.i64(a)]) == [expected], "if i64.\(op.rawValue) \(a), \(c)")
                }
            }
        }
    }

    /// The fused immediate branch on a loop back-edge: a negative offset, and
    /// the shape the benchmark loops actually take.
    @Test
    func fusedImmediateBranchOnALoopBackEdge() throws {
        let wat = """
            (module
                (func (export "run") (param $n i32) (result i32) (local $i i32) (local $sum i32)
                    (loop $continue
                        (local.set $sum (i32.add (local.get $sum) (local.get $i)))
                        (local.set $i (i32.add (local.get $i) (i32.const 1)))
                        (br_if $continue (i32.lt_u (local.get $i) (local.get $n)))
                    )
                    (local.get $sum)
                )
                ;; The same loop, but the bound is a constant: the back-edge is a
                ;; fused compare-with-a-constant branch.
                (func (export "runconst") (result i32) (local $i i32) (local $sum i32)
                    (loop $continue
                        (local.set $sum (i32.add (local.get $sum) (local.get $i)))
                        (local.set $i (i32.add (local.get $i) (i32.const 1)))
                        (br_if $continue (i32.lt_u (local.get $i) (i32.const 10)))
                    )
                    (local.get $sum)
                )
            )
            """
        let text = try Self.dump(wat)
        // Issue 031: the increment writes the counter's slot *and* leaves it
        // in `ireg`, and the back edge compares `ireg` against the immediate,
        // so the loop's exit test reads no frame slot at all.
        #expect(text.contains("br_if.i32.lt_u acc, imm:10, -"), "no fused back-edge: \(text)")
        #expect(
            text.contains("reg:0 = acc = i32.add reg:0, imm:1"),
            "counter increment not inlined: \(text)")
        #expect(!text.contains("Const "), "constant pool not empty: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            let runconst = try #require(instance.exports[function: "runconst"])
            #expect(try run([.i32(10)]) == [.i32(45)])
            #expect(try runconst([]) == [.i32(45)])
        }
    }

    /// A comparison against a constant whose result is stored in a local is not
    /// dead after the branch, so the standalone immediate form has to survive.
    @Test
    func immediateComparisonStoredInALocalIsNotFused() throws {
        let wat = """
            (module
                (func (export "f") (param $a i32) (result i32) (local $c i32)
                    (local.set $c (i32.lt_u (local.get $a) (i32.const 5)))
                    (block
                        (br_if 0 (local.get $c))
                        (return (i32.mul (local.get $c) (i32.const 10)))
                    )
                    (i32.add (local.get $c) (i32.const 1))
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("i32.lt_u reg:-4, imm:5"), "immediate compare missing: \(text)")
        #expect(!text.contains("br_if.i32"), "unexpectedly fused: \(text)")

        try Self.withInstances(wat) { instance in
            let f = try #require(instance.exports[function: "f"])
            #expect(try f([.i32(1)]) == [.i32(2)])
            #expect(try f([.i32(9)]) == [.i32(0)])
        }
    }

    // MARK: - Relinking

    /// The result of an immediate-operand instruction relinks straight into a
    /// local, exactly as the register-register form does, so no `copy` is left.
    @Test
    func immediateResultRelinksIntoALocal() throws {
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
        #expect(text.contains("reg:0 = i32.add reg:-4, imm:3"), "add not relinked: \(text)")
        #expect(text.contains("reg:0 = i32.shl reg:0, imm:2"), "shl not relinked: \(text)")
        #expect(text.contains("reg:0 = i32.xor reg:0, imm:-1"), "xor (tee) not relinked: \(text)")
        // The only copy left is the one that moves the result into the result
        // slot; the three producers all write the local directly.
        #expect(
            text.components(separatedBy: "copy").count - 1 == 1,
            "a copy survived relinking: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            for x in Self.i32Values {
                #expect(try run([.i32(x)]) == [.i32(~((x &+ 3) << 2))])
            }
        }
    }

    // MARK: - Constant pool

    /// A constant consumed only by immediate-operand instructions, by a
    /// `local.set` or across a branch never reaches the constant pool: the pool
    /// slot is allocated lazily, on the first *register* read of the constant.
    @Test
    func constantsUsedOnlyAsImmediatesLeaveThePoolEmpty() throws {
        let wat = """
            (module
                (func (export "run") (param $x i32) (result i32) (local $y i32)
                    (local.set $y (i32.const 99))              ;; const32 into the local
                    (local.set $y (i32.add (local.get $y) (i32.const 3)))
                    (i32.mul (local.get $y) (i32.const 5))     ;; immediate operand
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(!text.contains("Const "), "constant pool is not empty: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i32(0)]) == [.i32((99 + 3) * 5)])
        }
    }

    /// A constant that *is* read as a register still gets a pool slot, and the
    /// same bit pattern is shared between uses.
    @Test
    func constantReadAsARegisterStillUsesThePool() throws {
        let wat = """
            (module
                (func (export "run") (param $x i32) (result i32)
                    ;; `i32.div_u` has no immediate form, so `3` has to be in a slot.
                    (i32.div_u (local.get $x) (i32.const 3))
                )
                (func (export "run2") (param $x i32) (result i32)
                    (i32.rem_u (local.get $x) (i32.const 3))
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("Const 0 = UntypedValue(storage: 3)"), "\(text)")
        #expect(!text.contains("Const 1 ="), "constant not shared: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            let run2 = try #require(instance.exports[function: "run2"])
            #expect(try run([.i32(10)]) == [.i32(3)])
            #expect(try run2([.i32(10)]) == [.i32(1)])
        }
    }

    // MARK: - Threading-model gate

    /// A default token-threaded engine keeps today's bytecode exactly: no
    /// immediate-operand instruction is emitted, and the constants go back to
    /// the pool. (They cost more than they save in the token dispatch switch;
    /// see `InstructionTranslator.emitsImmediateOperandForms`.)
    @Test
    func tokenThreadingKeepsTheRegisterRegisterForms() throws {
        let wat = """
            (module
                (func (export "run") (param $x i32) (result i32)
                    (block
                        (br_if 0 (i32.eq (i32.add (local.get $x) (i32.const 3)) (i32.const 7)))
                        (return (i32.const 0))
                    )
                    (i32.const 1)
                )
            )
            """
        let gated = try Self.dumpTokenDefault(wat)
        #expect(!gated.contains("imm:"), "immediate form emitted under token threading: \(gated)")
        #expect(gated.contains("i32.add reg:-4, reg:"), "\(gated)")
        #expect(gated.contains("br_if.i32.eq reg:"), "the register-register fusion is gone: \(gated)")
        #expect(gated.contains("Const "), "\(gated)")

        // Under direct threading the same source becomes an immediate `add`
        // that produces straight into the accumulator, which the compare+branch
        // then reads -- the three optimisations composing, with the accumulator
        // (which removes a whole slot round trip) winning the comparison over
        // the immediate comparand.
        let forced = try Self.dump(wat)
        #expect(forced.contains("acc = i32.add reg:-4, imm:3"), "\(forced)")
        // Issue 031 closed the last gap: the comparand is an immediate too,
        // so the fused branch reads neither operand from a frame slot.
        #expect(forced.contains("br_if.i32.eq acc, imm:7"), "\(forced)")
        #expect(
            !forced.contains("UntypedValue(storage: 3)"),
            "the addend reached the constant pool: \(forced)")

        // Both lowerings must compute the same thing.
        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            for x in Self.i32Values {
                #expect(try run([.i32(x)]) == [.i32(x &+ 3 == 7 ? 1 : 0)])
            }
        }
        try Self.withTokenDefaultInstance(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            for x in Self.i32Values {
                #expect(try run([.i32(x)]) == [.i32(x &+ 3 == 7 ? 1 : 0)])
            }
        }
    }

    // MARK: - Fused bit test against a constant mask

    /// `x & mask` feeding a branch fuses into `brIf{Not}{I32,I64}AndImm`, so
    /// the immediate-operand `and` and issue 023's bit-test branch compose
    /// instead of excluding each other.
    @Test
    func fusedBitTestAgainstAConstantMaskI32() throws {
        let wat = """
            (module
                (func (export "brif") (param $a i32) (result i32)
                    (block
                        (br_if 0 (i32.and (local.get $a) (i32.const 8)))
                        (return (i32.const 0))
                    )
                    (i32.const 1)
                )
                (func (export "iff") (param $a i32) (result i32)
                    (if (i32.and (local.get $a) (i32.const 8))
                        (then (return (i32.const 1)))
                    )
                    (i32.const 0)
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("br_if.i32.and reg:-4, imm:8"), "not fused: \(text)")
        #expect(text.contains("br_if.not.i32.and reg:-4, imm:8"), "if not fused: \(text)")
        #expect(!text.contains("= i32.and "), "the and survived: \(text)")
        #expect(
            !text.contains("UntypedValue(storage: 8)"),
            "the mask reached the constant pool: \(text)")

        try Self.withInstances(wat) { instance in
            let brif = try #require(instance.exports[function: "brif"])
            let iff = try #require(instance.exports[function: "iff"])
            for a in Self.i32Values {
                let expected = Value.i32((a & 8) != 0 ? 1 : 0)
                #expect(try brif([.i32(a)]) == [expected], "br_if i32.and \(a)")
                #expect(try iff([.i32(a)]) == [expected], "if i32.and \(a)")
            }
        }
    }

    /// An `i64.and` cannot be a branch condition directly (a condition is an
    /// `i32`), so the 64-bit forms are reached through `i64.eqz`, exactly as in
    /// `FusedBitTestBranchTests`.
    @Test
    func fusedBitTestAgainstAConstantMaskI64() throws {
        let wat = """
            (module
                ;; `i64.and; i64.eqz; br_if` -> `br_if.not.i64.and`
                (func (export "eqz") (param $a i64) (result i32)
                    (block
                        (br_if 0 (i64.eqz (i64.and (local.get $a) (i64.const 8))))
                        (return (i32.const 0))
                    )
                    (i32.const 1)
                )
                ;; one more `i32.eqz` flips it back to `br_if.i64.and`
                (func (export "eqzeqz") (param $a i64) (result i32)
                    (block
                        (br_if 0 (i32.eqz (i64.eqz (i64.and (local.get $a) (i64.const 8)))))
                        (return (i32.const 0))
                    )
                    (i32.const 1)
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("br_if.not.i64.and reg:-4, imm:8"), "not fused: \(text)")
        #expect(text.contains("br_if.i64.and reg:-4, imm:8"), "not fused: \(text)")
        #expect(!text.contains("= i64.and "), "the and survived: \(text)")

        try Self.withInstances(wat) { instance in
            let eqz = try #require(instance.exports[function: "eqz"])
            let eqzeqz = try #require(instance.exports[function: "eqzeqz"])
            for a in Self.i64Values {
                let isSet = (a & 8) != 0
                #expect(try eqz([.i64(a)]) == [.i32(isSet ? 0 : 1)], "eqz i64.and \(a)")
                #expect(try eqzeqz([.i64(a)]) == [.i32(isSet ? 1 : 0)], "eqzeqz i64.and \(a)")
            }
        }
    }

    /// A 64-bit mask whose low half is zero: the `i32` bit test would get this
    /// wrong, and the constant does not fit the immediate either, so it must
    /// fall back to the register-register `brIfI64And`.
    @Test
    func fusedBitTestWithAWideMaskFallsBackToTheRegisterForm() throws {
        let wat = """
            (module
                (func (export "brif") (param $a i64) (result i32)
                    (block
                        (br_if 0 (i32.eqz (i64.eqz (i64.and (local.get $a) (i64.const 0x1_0000_0000)))))
                        (return (i32.const 0))
                    )
                    (i32.const 1)
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("br_if.i64.and reg:-4, reg:"), "not fused: \(text)")
        #expect(!text.contains("br_if.i64.and reg:-4, imm:"), "wide mask inlined: \(text)")

        try Self.withInstances(wat) { instance in
            let brif = try #require(instance.exports[function: "brif"])
            for a in Self.i64Values {
                #expect(try brif([.i64(a)]) == [.i32((a & 0x1_0000_0000) != 0 ? 1 : 0)], "\(a)")
            }
        }
    }

    // MARK: - Cooperating with the superinstruction and accumulator folds

    /// A superinstruction folding an immediate producer must use the operation
    /// the *instruction* performs, not the one the source wrote.
    ///
    /// `x - c` is emitted as `x + (-c)`, so `(x - c) * y` folds to
    /// `i32.add.mul x, (-c), y`. Recording the source's `sub` instead computes
    /// `(x - (-c)) * y`, which is off by `2c` -- and turned
    /// `execute/word-count` into an infinite loop.
    @Test(arguments: ["add", "and", "sub"])
    func superinstructionOverAnImmediateSubtraction(_ consumer: String) throws {
        let wat = """
            (module
                (func (export "run") (param $a i32) (param $b i32) (result i32)
                    (i32.\(consumer) (i32.sub (local.get $a) (i32.const 3)) (local.get $b)))
                (func (export "run64") (param $a i64) (param $b i64) (result i64)
                    (i64.\(consumer) (i64.sub (local.get $a) (i64.const 3)) (local.get $b)))
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("i32.add.\(consumer) reg:-5,"), "not folded as an add: \(text)")
        #expect(!text.contains("i32.sub."), "folded as a subtraction: \(text)")
        // The negated constant is what reaches the pool.
        #expect(text.contains("UntypedValue(storage: 4294967293)"), "\(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            let run64 = try #require(instance.exports[function: "run64"])
            for a in Self.i32Values {
                for b in Self.i32Values {
                    let x = a &- 3
                    let expected: UInt32
                    switch consumer {
                    case "add": expected = x &+ b
                    case "and": expected = x & b
                    default: expected = x &- b
                    }
                    #expect(try run([.i32(a), .i32(b)]) == [.i32(expected)], "\(a) \(b)")
                }
            }
            for a in Self.i64Values {
                for b in Self.i64Values {
                    let x = a &- 3
                    let expected: UInt64
                    switch consumer {
                    case "add": expected = x &+ b
                    case "and": expected = x & b
                    default: expected = x &- b
                    }
                    #expect(try run64([.i64(a), .i64(b)]) == [.i64(expected)], "\(a) \(b)")
                }
            }
        }
    }

    /// An immediate instruction is still an accumulator producer: the chain
    /// starts at `<op>ImmToAcc` rather than stopping because the head takes a
    /// constant.
    @Test
    func immediateProducesIntoTheAccumulator() throws {
        let wat = """
            (module
                (func (export "run") (param $a i32) (param $b i32) (result i32)
                    (i32.and (i32.shl (local.get $a) (i32.const 3)) (local.get $b)))
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("acc = i32.shl reg:-5, imm:3"), "no immediate producer: \(text)")
        #expect(text.contains("i32.and acc,"), "the consumer did not read acc: \(text)")
        #expect(!text.contains("Const "), "constant pool not empty: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            for a in Self.i32Values {
                for b in Self.i32Values {
                    #expect(try run([.i32(a), .i32(b)]) == [.i32((a << 3) & b)], "\(a) \(b)")
                }
            }
        }
    }

    /// The constant-pool reservation is capped, and a function whose constants
    /// overflow the cap still translates and runs: the extra constants are
    /// materialized with `const32`/`const64` into their stack slots instead.
    @Test
    func constantPoolOverflowFallsBackToMaterialization() throws {
        // The pool size is `min(max(codeSize / 20, 4), 128)` slots, so a short
        // function with many distinct constants exhausts it.
        var body = "(i32.const 1000000)"
        for i in 1...400 {
            // `i32.div_u` has no immediate form, so every one of these
            // constants has to be read as a register and wants a pool slot.
            body = "(i32.div_u \(body) (i32.const \(i * 7 + 1)))"
        }
        let wat = """
            (module
                (func (export "run") (result i32)
                    (i32.add \(body) (i32.const 1)))
            )
            """
        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([]) == [.i32(1)])
        }
    }
}
