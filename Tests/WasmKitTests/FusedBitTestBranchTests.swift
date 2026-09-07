import Testing
import WAT

@_spi(OnlyForCLI) @testable import WasmKit

/// Tests for the fused bit-test + branch instructions
/// (`brIf{,Not}{I32,I64}And`) and the translator rewrite that produces them.
///
/// The shape being fused is `x & mask` consumed directly by a conditional
/// branch -- what LLVM emits for every bitset read and flag check. Both
/// polarities are real opcodes, so `br_if`, `if` and the `i32.eqz` chain must
/// each pick the right one.
@Suite
struct FusedBitTestBranchTests {

    // MARK: - Helpers

    /// Boundary masks: zero, single low bit, the sign bit, all ones.
    static let i32Values: [UInt32] = [0, 1, 2, 3, 0x8000_0000, 0x7fff_ffff, 0xffff_ffff, 0x0000_ff00]
    /// Includes values whose **low 32 bits are zero** but which are not zero:
    /// `brIf`/`brIfNot` read only `sp[i32:]`, so a 64-bit bit test that used
    /// them would answer "no bits set" for `0x1_0000_0000`.
    static let i64Values: [UInt64] = [
        0, 1, 0x1_0000_0000, 0x8000_0000_0000_0000, 0xffff_ffff_0000_0000,
        0xffff_ffff_ffff_ffff, 0x0000_0000_ffff_ffff, 0x0000_ff00_0000_0000,
    ]

    /// Compiles `wat` and returns the textual instruction sequence dump, with
    /// the printer's ANSI colouring stripped.
    static func dump(_ wat: String) throws -> String {
        let module = try parseWasm(bytes: wat2wasm(wat))
        // `dumpFunctions` requires the token threading model.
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

    /// Instantiates `wat` under both threading models so both the
    /// direct-threaded handler and the token-threaded switch arm are exercised.
    static func withInstances(_ wat: String, _ body: (Instance) throws -> Void) throws {
        for model in [EngineConfiguration.ThreadingModel.direct, .token] {
            let module = try parseWasm(bytes: wat2wasm(wat))
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: model)))
            try body(try module.instantiate(store: store))
        }
    }

    // MARK: - i32

    /// `br_if` and `if` on an `i32.and`, plus the `i32.eqz` chain.
    static let i32Module = """
        (module
            ;; `br_if` on a result-less block: the no-copy fast path.
            ;; Expect `br_if.i32.and`.
            (func (export "brif") (param $a i32) (param $b i32) (result i32)
                (block
                    (br_if 0 (i32.and (local.get $a) (local.get $b)))
                    (return (i32.const 0))
                )
                (i32.const 1)
            )
            ;; `if` emits `br_if_not`, so the fused form is the other polarity.
            ;; Expect `br_if.not.i32.and`.
            (func (export "iff") (param $a i32) (param $b i32) (result i32)
                (if (i32.and (local.get $a) (local.get $b))
                    (then (return (i32.const 1)))
                )
                (i32.const 0)
            )
            ;; `i32.eqz` between the `and` and the branch: the whole chain
            ;; collapses into one branch of the flipped polarity.
            ;; Expect `br_if.not.i32.and`, and no `i32.eqz` left.
            (func (export "eqz") (param $a i32) (param $b i32) (result i32)
                (block
                    (br_if 0 (i32.eqz (i32.and (local.get $a) (local.get $b))))
                    (return (i32.const 0))
                )
                (i32.const 1)
            )
            ;; `br_if` out of a block with a result: the landing pad is
            ;; collapsed away, so the fused branch keeps its polarity.
            (func (export "brifcopy") (param $a i32) (param $b i32) (result i32)
                (block (result i32)
                    (i32.add (i32.const 1) (i32.const 0))
                    (br_if 0 (i32.and (local.get $a) (local.get $b)))
                    (drop)
                    (i32.const 0)
                )
            )
        )
        """

    @Test
    func fuseI32And() throws {
        let text = try Self.dump(Self.i32Module)
        #expect(text.contains("br_if.i32.and "), "not fused for br_if: \(text)")
        #expect(text.contains("br_if.not.i32.and "), "not fused for if: \(text)")
        // The standalone `and` and the `i32.eqz` must be gone entirely.
        #expect(!text.contains("= i32.and "), "and survived: \(text)")
        #expect(!text.contains("i32.eqz"), "eqz survived: \(text)")

        try Self.withInstances(Self.i32Module) { instance in
            let brif = try #require(instance.exports[function: "brif"])
            let iff = try #require(instance.exports[function: "iff"])
            let eqz = try #require(instance.exports[function: "eqz"])
            let brifcopy = try #require(instance.exports[function: "brifcopy"])
            for a in Self.i32Values {
                for b in Self.i32Values {
                    let taken = (a & b) != 0
                    let expected: Value = .i32(taken ? 1 : 0)
                    // `eqz` branches on the complement, so it answers the opposite.
                    let expectedEqz: Value = .i32(taken ? 0 : 1)
                    let args: [Value] = [.i32(a), .i32(b)]
                    #expect(try brif(args) == [expected], "br_if i32.and \(a), \(b)")
                    #expect(try iff(args) == [expected], "if i32.and \(a), \(b)")
                    #expect(try eqz(args) == [expectedEqz], "eqz i32.and \(a), \(b)")
                    #expect(try brifcopy(args) == [expected], "br_if(copy) i32.and \(a), \(b)")
                }
            }
        }
    }

    // MARK: - i64

    /// An `i64.and` cannot be a branch condition directly (a condition is an
    /// `i32`), so the two 64-bit opcodes are reached through `i64.eqz`:
    /// one `eqz` gives `br_if.not.i64.and`, a second one flips back to
    /// `br_if.i64.and`.
    static let i64Module = """
        (module
            ;; `i64.and; i64.eqz; br_if` -> `br_if.not.i64.and`
            (func (export "eqz") (param $a i64) (param $b i64) (result i32)
                (block
                    (br_if 0 (i64.eqz (i64.and (local.get $a) (local.get $b))))
                    (return (i32.const 0))
                )
                (i32.const 1)
            )
            ;; `i64.and; i64.eqz; i32.eqz; br_if` -> `br_if.i64.and`
            (func (export "eqzeqz") (param $a i64) (param $b i64) (result i32)
                (block
                    (br_if 0 (i32.eqz (i64.eqz (i64.and (local.get $a) (local.get $b)))))
                    (return (i32.const 0))
                )
                (i32.const 1)
            )
            ;; `i64.and; i64.eqz; if` -> `br_if.i64.and` (the `if` inverts again)
            (func (export "iff") (param $a i64) (param $b i64) (result i32)
                (if (i64.eqz (i64.and (local.get $a) (local.get $b)))
                    (then (return (i32.const 1)))
                )
                (i32.const 0)
            )
        )
        """

    @Test
    func fuseI64And() throws {
        let text = try Self.dump(Self.i64Module)
        #expect(text.contains("br_if.i64.and "), "not fused for the double negation: \(text)")
        #expect(text.contains("br_if.not.i64.and "), "not fused for eqz: \(text)")
        #expect(!text.contains("= i64.and "), "and survived: \(text)")
        #expect(!text.contains("i64.eqz"), "i64.eqz survived: \(text)")
        #expect(!text.contains("i32.eqz"), "i32.eqz survived: \(text)")

        try Self.withInstances(Self.i64Module) { instance in
            let eqz = try #require(instance.exports[function: "eqz"])
            let eqzeqz = try #require(instance.exports[function: "eqzeqz"])
            let iff = try #require(instance.exports[function: "iff"])
            for a in Self.i64Values {
                for b in Self.i64Values {
                    let isZero = (a & b) == 0
                    let args: [Value] = [.i64(a), .i64(b)]
                    #expect(try eqz(args) == [.i32(isZero ? 1 : 0)], "eqz i64.and \(a), \(b)")
                    #expect(try eqzeqz(args) == [.i32(isZero ? 0 : 1)], "eqzeqz i64.and \(a), \(b)")
                    #expect(try iff(args) == [.i32(isZero ? 1 : 0)], "if i64.eqz(i64.and) \(a), \(b)")
                }
            }
        }
    }

    /// The 64-bit forms must look at the whole slot. A 32-bit bit test on
    /// values whose low half is zero would say "no bits set" and take the
    /// wrong branch; this pins that down separately from the table above.
    @Test
    func i64AndOnlyHighBitsSet() throws {
        let wat = """
            (module
                (func (export "nonzero") (param $a i64) (param $b i64) (result i32)
                    (block
                        (br_if 0 (i64.eqz (i64.and (local.get $a) (local.get $b))))
                        (return (i32.const 1))
                    )
                    (i32.const 0)
                )
            )
            """
        #expect(try Self.dump(wat).contains("br_if.not.i64.and "))
        try Self.withInstances(wat) { instance in
            let f = try #require(instance.exports[function: "nonzero"])
            // Every pair here has a zero low 32 bits and a non-zero `and`.
            let pairs: [(UInt64, UInt64)] = [
                (0x1_0000_0000, 0x1_0000_0000),
                (0x8000_0000_0000_0000, 0xffff_ffff_0000_0000),
                (0xffff_ffff_0000_0000, 0x0000_ff00_0000_0000),
            ]
            for (a, b) in pairs {
                #expect(try f([.i64(a), .i64(b)]) == [.i32(1)], "0x\(String(a, radix: 16)) & 0x\(String(b, radix: 16))")
            }
            // And the complement: a non-zero low half with a zero `and`.
            #expect(try f([.i64(0x0000_0000_ffff_ffff), .i64(0xffff_ffff_0000_0000)]) == [.i32(0)])
        }
    }

    // MARK: - Cases that must not fuse

    /// The `and`'s result is also stored to a local, so its slot is live past
    /// the branch: the write must not disappear and the pair must not fuse.
    @Test
    func andStoredInLocalIsNotFused() throws {
        let wat = """
            (module
                (func (export "f") (param $a i32) (param $b i32) (result i32) (local $t i32)
                    (local.set $t (i32.and (local.get $a) (local.get $b)))
                    (block
                        (br_if 0 (local.get $t))
                        (return (i32.const 0))
                    )
                    ;; The masked value itself is the result, so it must have
                    ;; survived in the local.
                    (local.get $t)
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("= i32.and "), "the and must survive: \(text)")
        #expect(!text.contains("br_if.i32.and"), "must not fuse: \(text)")
        #expect(!text.contains("br_if.not.i32.and"), "must not fuse: \(text)")

        try Self.withInstances(wat) { instance in
            let f = try #require(instance.exports[function: "f"])
            #expect(try f([.i32(0xff00), .i32(0x0f0f)]) == [.i32(0x0f00)])
            #expect(try f([.i32(0xff00), .i32(0x00ff)]) == [.i32(0)])
        }
    }

    /// A `local.tee` of the `and` keeps the value on the stack *and* in the
    /// local; the branch still consumes a live slot, so nothing is rewound.
    @Test
    func andTeedIntoLocalIsNotFused() throws {
        let wat = """
            (module
                (func (export "f") (param $a i32) (param $b i32) (result i32) (local $t i32)
                    (block
                        (br_if 0 (local.tee $t (i32.and (local.get $a) (local.get $b))))
                        (return (i32.const 0))
                    )
                    (local.get $t)
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("= i32.and "), "the and must survive: \(text)")
        #expect(!text.contains("br_if.i32.and"), "must not fuse: \(text)")

        try Self.withInstances(wat) { instance in
            let f = try #require(instance.exports[function: "f"])
            #expect(try f([.i32(0xff00), .i32(0x0f0f)]) == [.i32(0x0f00)])
            #expect(try f([.i32(0xff00), .i32(0x00ff)]) == [.i32(0)])
        }
    }

    /// A label between the `and` and the branch pins the buffer, so the rewind
    /// is refused.
    @Test
    func labelBetweenAndAndBranchIsNotFused() throws {
        let wat = """
            (module
                (func (export "f") (param $a i32) (param $b i32) (result i32)
                    (block $out
                        (i32.and (local.get $a) (local.get $b))
                        (block)  ;; pins a label right after the `and`
                        (br_if $out)
                        (return (i32.const 0))
                    )
                    (i32.const 1)
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("= i32.and "), "the and must survive: \(text)")

        try Self.withInstances(wat) { instance in
            let f = try #require(instance.exports[function: "f"])
            #expect(try f([.i32(0xff00), .i32(0x0f0f)]) == [.i32(1)])
            #expect(try f([.i32(0xff00), .i32(0x00ff)]) == [.i32(0)])
        }
    }

    // MARK: - Back-edge

    /// A fused bit test on a loop back-edge, i.e. a negative offset. This is
    /// the shape the prime-sieve counting loop has.
    @Test
    func fusedBitTestInLoop() throws {
        let wat = """
            (module
                ;; Counts the set bits of `$x` by testing bit 0 and shifting.
                (func (export "popcount") (param $x i32) (result i32) (local $n i32)
                    (block $done
                        (loop $loop
                            (br_if $done (i32.eqz (local.get $x)))
                            (if (i32.and (local.get $x) (i32.const 1))
                                (then (local.set $n (i32.add (local.get $n) (i32.const 1))))
                            )
                            (local.set $x (i32.shr_u (local.get $x) (i32.const 1)))
                            (br $loop)
                        )
                    )
                    (local.get $n)
                )
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("br_if.not.i32.and "), "not fused: \(text)")
        #expect(!text.contains("= i32.and "), "and survived: \(text)")

        try Self.withInstances(wat) { instance in
            let f = try #require(instance.exports[function: "popcount"])
            for v: UInt32 in [0, 1, 2, 3, 0xffff_ffff, 0x8000_0000, 0xdead_beef, 42] {
                #expect(try f([.i32(v)]) == [.i32(UInt32(v.nonzeroBitCount))], "popcount 0x\(String(v, radix: 16))")
            }
        }
    }
}
