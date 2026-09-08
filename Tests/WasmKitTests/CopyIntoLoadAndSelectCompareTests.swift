import Testing
import WAT

@_spi(OnlyForCLI) @testable import WasmKit

/// Tests for issue 049: the `copyStack` folded into the load that reads what it
/// copied, and `select` whose condition is an integer comparison.
///
/// Both are peepholes over an adjacency, so what needs pinning is not the
/// arithmetic (the spec suite covers `i32.load` and `select` densely) but the
/// translator's *choices*: which pairs fuse, which are refused because control
/// can reach the consumer without having run the producer, and that every
/// aliasing of the registers involved still behaves like the two instructions
/// the fused one replaces. Every module runs under both threading models.
@Suite
struct CopyIntoLoadAndSelectCompareTests {

    /// A dump with every optional lowering the direct-threaded engine uses
    /// turned on, so the token-threaded disassembly is the one direct threading
    /// really executes.
    static func dump(_ wat: String) throws -> String {
        let module = try parseWasm(bytes: wat2wasm(wat))
        var configuration = EngineConfiguration(threadingModel: .token)
        configuration.foldsIntegerOperationPairs = true
        configuration.usesAccumulator = true
        configuration.emitsNarrowMemoryAccess = true
        configuration.emitsImmediateOperands = true
        let store = Store(engine: Engine(configuration: configuration))
        let instance = try module.instantiate(store: store)
        var out = ""
        try instance.dumpFunctions(to: &out, module: module)
        var stripped = ""
        var inEscape = false
        for c in out {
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

    static func withInstances(_ wat: String, _ body: (Instance) throws -> Void) throws {
        for model in [EngineConfiguration.ThreadingModel.direct, .token] {
            let module = try parseWasm(bytes: wat2wasm(wat))
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: model)))
            try body(try module.instantiate(store: store))
        }
    }

    /// 16 bytes of memory with a recognisable pattern, as a `data` segment.
    ///
    /// Byte `i` is `0x80 + i`, so every byte has its top bit set and a signed
    /// narrow load differs from an unsigned one at every width.
    static let memory = """
            (memory 1)
            (data (i32.const 0) "\\80\\81\\82\\83\\84\\85\\86\\87\\88\\89\\8a\\8b\\8c\\8d\\8e\\8f")
        """

    // MARK: - Part A: `copy` folded into the load that reads it

    /// The canonical shape, and `core_list_reverse`'s: a local is written from
    /// another local and immediately used as a load address.
    @Test
    func copyIntoLoadIsFused() throws {
        let wat = """
            (module
                \(Self.memory)
                (func (export "run") (param $p i32) (result i32) (local $c i32)
                    (local.set $c (local.get $p))
                    (i32.add (i32.load (local.get $c)) (local.get $c))
                )
            )
            """
        let text = try Self.dump(wat)
        // The fused form prints as one line: the copy, then the load reading the
        // copy's *source*. The only standalone copy left is the function's
        // return-value store into the result slot.
        let lines = text.split(separator: "\n").map(String.init)
        #expect(
            lines.contains { $0.contains(" = copy reg:-4 ; ") && $0.contains("i32.load reg:-4") },
            "expected a fused copy+load: \(text)")
        let standaloneCopies = lines.filter {
            $0.contains("= copy reg:") && !$0.contains(" ; ") && !$0.contains("reg:-4 = copy")
        }
        #expect(standaloneCopies.isEmpty, "copy was not folded into the load: \(text)")

        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            // mem[4..8] little-endian = 0x87868584, plus the address 4.
            #expect(try run([.i32(4)]) == [.i32(0x8786_8584 &+ 4)])
            #expect(try run([.i32(0)]) == [.i32(0x8382_8180)])
        }
    }

    /// The fused instruction's own result is the slot the copy writes
    /// (`copy c <- p ; c = load(c)`). The copy still runs first and the load's
    /// store wins, exactly as the two instructions did.
    @Test
    func fusedLoadWhoseResultIsTheCopyDestination() throws {
        let wat = """
            (module
                \(Self.memory)
                (func (export "run") (param $p i32) (result i32) (local $c i32)
                    (local.set $c (local.get $p))
                    (local.set $c (i32.load (local.get $c)))
                    (local.get $c)
                )
            )
            """
        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i32(0)]) == [.i32(0x8382_8180)])
            #expect(try run([.i32(8)]) == [.i32(0x8B8A_8988)])
        }
    }

    /// A label pinned exactly at the load means control can arrive there
    /// without having executed the copy, so the fusion must be refused.
    ///
    /// This is the test that fails loudly if `lastCopy`'s label guard is ever
    /// dropped: fusing here would make the `then` arm load through the `else`
    /// arm's address.
    @Test
    func labelAtTheLoadBlocksTheFusion() throws {
        let wat = """
            (module
                \(Self.memory)
                (func (export "run") (param $p i32) (param $q i32) (param $k i32) (result i32)
                    (local $c i32)
                    (if (local.get $k)
                        (then (local.set $c (local.get $p)))
                        (else (local.set $c (local.get $q))))
                    (i32.load (local.get $c))
                )
            )
            """
        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i32(0), .i32(8), .i32(1)]) == [.i32(0x8382_8180)])
            #expect(try run([.i32(0), .i32(8), .i32(0)]) == [.i32(0x8B8A_8988)])
        }
    }

    /// A fused load traps out of bounds exactly as the plain one does.
    @Test
    func fusedLoadStillTraps() throws {
        let wat = """
            (module
                \(Self.memory)
                (func (export "run") (param $p i32) (result i32) (local $c i32)
                    (local.set $c (local.get $p))
                    (i32.add (i32.load (local.get $c)) (local.get $c))
                )
            )
            """
        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(throws: (any Error).self) { try run([.i32(0xFFFF_FFF0)]) }
        }
    }

    /// Every width, signedness and result type of the family, against the value
    /// the unfused pair would have produced.
    @Test(
        arguments: [
            ("i32.load8_s", "i32", Int64(Int8(bitPattern: 0x84))),
            ("i32.load8_u", "i32", Int64(0x84)),
            ("i32.load16_s", "i32", Int64(Int16(bitPattern: 0x8584))),
            ("i32.load16_u", "i32", Int64(0x8584)),
            ("i64.load8_s", "i64", Int64(Int8(bitPattern: 0x84))),
            ("i64.load8_u", "i64", Int64(0x84)),
            ("i64.load16_s", "i64", Int64(Int16(bitPattern: 0x8584))),
            ("i64.load16_u", "i64", Int64(0x8584)),
            ("i64.load32_s", "i64", Int64(Int32(bitPattern: 0x8786_8584))),
            ("i64.load32_u", "i64", Int64(0x8786_8584)),
        ])
    func fusedNarrowLoadWidths(_ op: String, _ type: String, _ expected: Int64) throws {
        let wat = """
            (module
                \(Self.memory)
                (func (export "load") (param $p i32) (result \(type)) (local $c i32)
                    (local.set $c (local.get $p))
                    (\(op) (local.get $c))
                )
                (func (export "copied") (param $p i32) (result i32) (local $c i32)
                    (local.set $c (local.get $p))
                    (drop (\(op) (local.get $c)))
                    (local.get $c)
                )
            )
            """
        try Self.withInstances(wat) { instance in
            let load = try #require(instance.exports[function: "load"])
            let copied = try #require(instance.exports[function: "copied"])
            let got = try load([.i32(4)])
            switch got[0] {
            case .i32(let v): #expect(Int64(Int32(bitPattern: v)) == expected)
            case .i64(let v): #expect(Int64(bitPattern: v) == expected)
            default: Issue.record("unexpected result \(got)")
            }
            // The copy the load absorbed must still have happened.
            #expect(try copied([.i32(4)]) == [.i32(4)])
        }
    }

    /// `f32`/`f64` loads take the same family; the copied slot is the address,
    /// not the value, so nothing about the float representation is involved.
    @Test
    func fusedFloatLoad() throws {
        let wat = """
            (module
                (memory 1)
                (data (i32.const 0) "\\00\\00\\80\\3f\\00\\00\\00\\00\\00\\00\\f0\\3f")
                (func (export "f32") (param $p i32) (result f32) (local $c i32)
                    (local.set $c (local.get $p))
                    (f32.load (local.get $c))
                )
                (func (export "f64") (param $p i32) (result f64) (local $c i32)
                    (local.set $c (local.get $p))
                    (f64.load (local.get $c))
                )
            )
            """
        try Self.withInstances(wat) { instance in
            let f32 = try #require(instance.exports[function: "f32"])
            let f64 = try #require(instance.exports[function: "f64"])
            #expect(try f32([.i32(0)]) == [.f32(Float(1.0).bitPattern)])
            #expect(try f64([.i32(4)]) == [.f64(Double(1.0).bitPattern)])
        }
    }

    /// `copy a <- b ; copy c <- a` is a sequential move, which `copyStack2`
    /// cannot express -- but reading `b` for the second copy is the same value,
    /// so the pair folds after the rewrite (issue 049).
    @Test
    func sequentialCopiesArePaired() throws {
        let wat = """
            (module
                (func (export "run") (param $b i32) (result i32) (local $a i32) (local $c i32)
                    (local.set $a (local.get $b))
                    (local.set $c (local.get $a))
                    (i32.add (local.get $a) (local.get $c))
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("copy2"), "sequential copies were not paired: \(text)")
        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i32(21)]) == [.i32(42)])
        }
    }

    // MARK: - Part B: `select` with a comparison condition

    /// The ten integer comparison predicates, in Wasm spelling, with a
    /// reference implementation to check the fused `select` against.
    struct Predicate: Sendable {
        let wasm: String
        let apply: @Sendable (Int64, Int64, Bool) -> Bool

        static let all: [Predicate] = [
            Predicate(wasm: "eq") { a, b, _ in a == b },
            Predicate(wasm: "ne") { a, b, _ in a != b },
            Predicate(wasm: "lt_s") { a, b, _ in a < b },
            Predicate(wasm: "gt_s") { a, b, _ in a > b },
            Predicate(wasm: "le_s") { a, b, _ in a <= b },
            Predicate(wasm: "ge_s") { a, b, _ in a >= b },
            Predicate(wasm: "lt_u") { a, b, w in Self.unsigned(a, w) < Self.unsigned(b, w) },
            Predicate(wasm: "gt_u") { a, b, w in Self.unsigned(a, w) > Self.unsigned(b, w) },
            Predicate(wasm: "le_u") { a, b, w in Self.unsigned(a, w) <= Self.unsigned(b, w) },
            Predicate(wasm: "ge_u") { a, b, w in Self.unsigned(a, w) >= Self.unsigned(b, w) },
        ]

        /// `is64 == false` reads the value as a 32-bit unsigned quantity.
        static func unsigned(_ v: Int64, _ is64: Bool) -> UInt64 {
            is64 ? UInt64(bitPattern: v) : UInt64(UInt32(bitPattern: Int32(truncatingIfNeeded: v)))
        }
    }

    /// Operand pairs that separate the signed from the unsigned predicates and
    /// exercise both ends of the range.
    static let operandPairs: [(Int64, Int64)] = [
        (0, 0), (1, 0), (0, 1), (-1, 1), (1, -1), (-1, -2), (-2, -1),
        (7, 7), (Int64(Int32.min), Int64(Int32.max)), (Int64(Int32.max), Int64(Int32.min)),
    ]

    @Test(arguments: Predicate.all, ["i32", "i64"])
    func selectWithARegisterComparison(_ predicate: Predicate, _ type: String) throws {
        let wat = """
            (module
                (func (export "run") (param $a \(type)) (param $b \(type))
                                     (param $t i32) (param $f i32) (result i32)
                    (select (local.get $t) (local.get $f)
                            (\(type).\(predicate.wasm) (local.get $a) (local.get $b)))
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(
            text.contains("= select.\(type)."),
            "\(type).\(predicate.wasm) was not fused into the select: \(text)")
        #expect(
            !text.contains("= \(type).\(predicate.wasm) "),
            "the comparison survived: \(text)")

        let is64 = type == "i64"
        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            for (a, b) in Self.operandPairs {
                let expected = predicate.apply(a, b, is64) ? Int32(111) : Int32(222)
                let args: [Value] = [
                    is64 ? .i64(UInt64(bitPattern: a)) : .i32(UInt32(bitPattern: Int32(truncatingIfNeeded: a))),
                    is64 ? .i64(UInt64(bitPattern: b)) : .i32(UInt32(bitPattern: Int32(truncatingIfNeeded: b))),
                    .i32(111), .i32(222),
                ]
                #expect(
                    try run(args) == [.i32(UInt32(bitPattern: expected))],
                    "\(type).\(predicate.wasm)(\(a), \(b))")
            }
        }
    }

    @Test(arguments: Predicate.all, ["i32", "i64"])
    func selectWithAConstantComparison(_ predicate: Predicate, _ type: String) throws {
        // A constant that is negative when read as a signed value and huge when
        // read as an unsigned one, so the `S`/`U` predicates disagree on it.
        let constant: Int64 = -3
        let wat = """
            (module
                (func (export "run") (param $a \(type)) (param $t i32) (param $f i32) (result i32)
                    (select (local.get $t) (local.get $f)
                            (\(type).\(predicate.wasm) (local.get $a) (\(type).const \(constant))))
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(
            text.contains("= select.\(type).") && text.contains("imm:"),
            "\(type).\(predicate.wasm) against a constant was not fused: \(text)")

        let is64 = type == "i64"
        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            for (a, _) in Self.operandPairs {
                let expected = predicate.apply(a, constant, is64) ? Int32(111) : Int32(222)
                let args: [Value] = [
                    is64 ? .i64(UInt64(bitPattern: a)) : .i32(UInt32(bitPattern: Int32(truncatingIfNeeded: a))),
                    .i32(111), .i32(222),
                ]
                #expect(
                    try run(args) == [.i32(UInt32(bitPattern: expected))],
                    "\(type).\(predicate.wasm)(\(a), \(constant))")
            }
        }
    }

    /// The comparison's operands *are* the two candidates -- `min`, the shape
    /// `matrix_test`'s clamps have. Every operand is read before the store, so
    /// this must still be a `min`.
    @Test
    func selectWhoseComparisonOperandsAreItsCandidates() throws {
        let wat = """
            (module
                (func (export "min") (param $a i32) (param $b i32) (result i32)
                    (select (local.get $a) (local.get $b)
                            (i32.lt_s (local.get $a) (local.get $b)))
                )
                (func (export "max") (param $a i32) (param $b i32) (result i32)
                    (select (local.get $a) (local.get $b)
                            (i32.gt_s (local.get $a) (local.get $b)))
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("= select.i32.lt_s"), "not fused: \(text)")
        try Self.withInstances(wat) { instance in
            let min = try #require(instance.exports[function: "min"])
            let max = try #require(instance.exports[function: "max"])
            for (a, b) in Self.operandPairs {
                let x = Int32(truncatingIfNeeded: a), y = Int32(truncatingIfNeeded: b)
                #expect(try min([.i32(UInt32(bitPattern: x)), .i32(UInt32(bitPattern: y))])
                    == [.i32(UInt32(bitPattern: Swift.min(x, y)))])
                #expect(try max([.i32(UInt32(bitPattern: x)), .i32(UInt32(bitPattern: y))])
                    == [.i32(UInt32(bitPattern: Swift.max(x, y)))])
            }
        }
    }

    /// Both candidates are the same slot: the `csel` picks the same register
    /// either way and the predicate cannot be observed.
    @Test
    func selectWhoseCandidatesAreTheSameSlot() throws {
        let wat = """
            (module
                (func (export "run") (param $a i32) (param $b i32) (param $v i32) (result i32)
                    (select (local.get $v) (local.get $v)
                            (i32.lt_u (local.get $a) (local.get $b)))
                )
            )
            """
        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i32(1), .i32(2), .i32(9)]) == [.i32(9)])
            #expect(try run([.i32(2), .i32(1), .i32(9)]) == [.i32(9)])
        }
    }

    /// The relinked result is one of the comparison's operands *and* one of the
    /// candidates: everything is read before the single store.
    @Test
    func selectWhoseResultAliasesItsOperands() throws {
        let wat = """
            (module
                (func (export "run") (param $b i32) (param $x i32) (result i32) (local $a i32)
                    (local.set $a (local.get $x))
                    (local.set $a
                        (select (local.get $a) (local.get $b)
                                (i32.lt_s (local.get $a) (local.get $b))))
                    (local.get $a)
                )
            )
            """
        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i32(5), .i32(3)]) == [.i32(3)])
            #expect(try run([.i32(3), .i32(5)]) == [.i32(3)])
            #expect(try run([.i32(UInt32(bitPattern: -7)), .i32(2)])
                == [.i32(UInt32(bitPattern: -7))])
        }
    }

    /// `i32.eqz` of a value is `== 0` with the constant in the instruction.
    @Test
    func selectWithAnEqzCondition() throws {
        let wat = """
            (module
                (func (export "i32") (param $a i32) (param $t i32) (param $f i32) (result i32)
                    (select (local.get $t) (local.get $f) (i32.eqz (local.get $a)))
                )
                (func (export "i64") (param $a i64) (param $t i32) (param $f i32) (result i32)
                    (select (local.get $t) (local.get $f) (i64.eqz (local.get $a)))
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("select.i32.eq"), "i32.eqz not fused: \(text)")
        #expect(text.contains("select.i64.eq"), "i64.eqz not fused: \(text)")
        try Self.withInstances(wat) { instance in
            let i32 = try #require(instance.exports[function: "i32"])
            let i64 = try #require(instance.exports[function: "i64"])
            #expect(try i32([.i32(0), .i32(1), .i32(2)]) == [.i32(1)])
            #expect(try i32([.i32(5), .i32(1), .i32(2)]) == [.i32(2)])
            // The low half is zero but the value is not: an `i32` test would
            // wrongly say "zero" here.
            #expect(try i64([.i64(0x1_0000_0000), .i32(1), .i32(2)]) == [.i32(2)])
            #expect(try i64([.i64(0), .i32(1), .i32(2)]) == [.i32(1)])
        }
    }

    /// A float comparison has no fused `select`: NaN makes the complement
    /// rewrite unavailable, so the family is integer-only and the pair stays.
    @Test
    func floatComparisonConditionIsNotFused() throws {
        let wat = """
            (module
                (func (export "run") (param $a f64) (param $b f64)
                                     (param $t i32) (param $f i32) (result i32)
                    (select (local.get $t) (local.get $f) (f64.lt (local.get $a) (local.get $b)))
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(!text.contains("select.f"), "a float comparison was fused: \(text)")
        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.f64(1.0.bitPattern), .f64(2.0.bitPattern), .i32(1), .i32(2)]) == [.i32(1)])
            #expect(try run([.f64(2.0.bitPattern), .f64(1.0.bitPattern), .i32(1), .i32(2)]) == [.i32(2)])
            #expect(
                try run([.f64(Double.nan.bitPattern), .f64(1.0.bitPattern), .i32(1), .i32(2)])
                    == [.i32(2)])
        }
    }

    /// A bit test still travels in the accumulator (issue 029): `i32.and` has an
    /// accumulator-producing form, so `selectAcc` is one code slot where a fused
    /// compare would be two. The superinstruction must not preempt it.
    @Test
    func bitTestConditionStillUsesTheAccumulator() throws {
        let wat = """
            (module
                (func (export "run") (param $a i32) (param $t i32) (param $f i32) (result i32)
                    (select (local.get $t) (local.get $f)
                            (i32.and (local.get $a) (i32.const 1)))
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("select acc"), "the accumulator route was preempted: \(text)")
        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i32(3), .i32(1), .i32(2)]) == [.i32(1)])
            #expect(try run([.i32(4), .i32(1), .i32(2)]) == [.i32(2)])
        }
    }

    /// A label pinned at the `select` means the comparison may not have run, so
    /// the fusion is refused and both arms keep working.
    @Test
    func labelAtTheSelectBlocksTheFusion() throws {
        let wat = """
            (module
                (func (export "run") (param $a i32) (param $b i32) (param $k i32)
                                     (param $t i32) (param $f i32) (result i32)
                    (select (local.get $t) (local.get $f)
                            (if (result i32) (local.get $k)
                                (then (i32.lt_s (local.get $a) (local.get $b)))
                                (else (i32.gt_s (local.get $a) (local.get $b)))))
                )
            )
            """
        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            // k != 0 -> a < b
            #expect(try run([.i32(1), .i32(2), .i32(1), .i32(111), .i32(222)]) == [.i32(111)])
            #expect(try run([.i32(2), .i32(1), .i32(1), .i32(111), .i32(222)]) == [.i32(222)])
            // k == 0 -> a > b
            #expect(try run([.i32(1), .i32(2), .i32(0), .i32(111), .i32(222)]) == [.i32(222)])
            #expect(try run([.i32(2), .i32(1), .i32(0), .i32(111), .i32(222)]) == [.i32(111)])
        }
    }

    /// A `v128` `select` is two instructions writing two slots, so it has no
    /// single fusable shape and keeps its condition in a frame slot.
    @Test
    func v128SelectWithAComparisonIsNotFused() throws {
        let wat = """
            (module
                (func (export "run") (param $a i32) (param $b i32) (result i32)
                    (i32x4.extract_lane 0
                        (select (v128.const i32x4 1 2 3 4) (v128.const i32x4 5 6 7 8)
                                (i32.lt_s (local.get $a) (local.get $b))))
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(!text.contains("select.i32"), "a v128 select was fused: \(text)")
        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            #expect(try run([.i32(1), .i32(2)]) == [.i32(1)])
            #expect(try run([.i32(2), .i32(1)]) == [.i32(5)])
        }
    }
}
