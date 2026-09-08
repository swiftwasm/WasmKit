import Testing
import WAT

@_spi(OnlyForCLI) @testable import WasmKit

/// Issue 043. Three properties of the float handlers, all of them invisible to a
/// result-value comparison and therefore not covered by the spec suite:
///
/// 1. **Every `f32` producer leaves the slot's high 32 bits zero.** The `f32`
///    arithmetic handlers compute the whole 64-bit slot as a two-lane vector
///    (`fmul.2s` and friends) instead of crossing to a GPR to zero-extend a 32-bit
///    result, which is correct only because every one of those operations maps the
///    high half's `+0.0` back to `+0.0`. `UntypedValue` and
///    ``UntypedValue/asAddressOffset()`` depend on that half being zero, so a
///    regression here is silent memory-address corruption, not a wrong float.
/// 2. **`min`/`max` are Wasm's, not IEEE `minNum`/`maxNum`.** They are now a single
///    `FMIN`/`FMAX` (`llvm.minimum`/`llvm.maximum`), so the NaN and signed-zero
///    behaviour comes from the hardware rather than from a Swift comparison chain.
/// 3. **The trapping `trunc` family traps at exactly the same boundaries** now that
///    it reaches its two traps by dispatching to a pseudo-instruction rather than
///    throwing, and converts with a saturating instruction inside the checked range.
@Suite
struct FloatSlotAndConversionTests {

    static func withInstances(_ wat: String, _ body: (Instance) throws -> Void) throws {
        try FusedCompareBranchTests.withInstances(wat, body)
    }

    // MARK: - 1. The `f32` slot's high half

    /// A module that writes the value of `expr` into an `f32` global, plus a control
    /// that writes an `f64` global.
    ///
    /// `global.set` copies the *whole* 64-bit stack slot into the global's storage
    /// (`GlobalEntity.rawStorage`), which the test reads back directly. The `f64`
    /// control proves the channel really does carry all 64 bits, so that a zero high
    /// half in the `f32` cases means something.
    static func slotModule(_ params: [String], _ expr: String) -> String {
        let paramDecls = params.enumerated().map { "(param $p\($0.offset) \($0.element))" }
            .joined(separator: " ")
        return """
            (module
                (global $g (export "g") (mut f32) (f32.const 0))
                (global $h (export "h") (mut f64) (f64.const 0))
                (func (export "run") \(paramDecls)
                    (global.set $g \(expr)))
                (func (export "control") (param $x f64)
                    (global.set $h (local.get $x)))
            )
            """
    }

    /// The raw 64-bit slot behind an exported global.
    static func rawSlot(_ instance: Instance, _ name: String) throws -> UInt64 {
        let global = try #require(instance.exports[global: name])
        return global.handle.rawStorage.lo
    }

    /// `f32` values that stress every classification: NaN payloads (quiet and
    /// signaling, both signs), infinities, both zeros, denormals and the extremes.
    static let f32Values: [Float32] = [
        0, -0.0, 1, -1, 3.5, -3.5, 0.1, 1e30, -1e30,
        .infinity, -.infinity,
        Float32(bitPattern: 0x7FC0_0000),  // canonical NaN
        Float32(bitPattern: 0xFFC0_0000),  // negative canonical NaN
        Float32(bitPattern: 0x7FA0_0000),  // signaling NaN
        Float32(bitPattern: 0x7F80_0001),  // signaling NaN, smallest payload
        Float32(bitPattern: 1),  // smallest denormal
        Float32(bitPattern: 0x807F_FFFF),  // largest negative denormal
        .greatestFiniteMagnitude, -.greatestFiniteMagnitude, .leastNormalMagnitude,
    ]

    static let f64Values: [Float64] = [
        0, -0.0, 1, -1, 3.5, 0.1, 1e300, -1e300, .infinity, -.infinity,
        Float64(bitPattern: 0x7FF8_0000_0000_0000),
        Float64(bitPattern: 0x7FF4_0000_0000_0000),
        Float64(bitPattern: 1),
        .greatestFiniteMagnitude, .leastNormalMagnitude,
    ]

    /// Every `f32`-producing instruction, with the parameter types it needs and the
    /// argument lists to run it with.
    static let f32Producers: [(name: String, params: [String], expr: String, args: [[Value]])] = {
        func f32Arg(_ v: Float32) -> Value { .f32(v.bitPattern) }
        func f64Arg(_ v: Float64) -> Value { .f64(v.bitPattern) }

        var cases: [(String, [String], String, [[Value]])] = []

        let binaries = ["add", "sub", "mul", "div", "min", "max", "copysign"]
        let binaryArgs: [[Value]] = {
            var out: [[Value]] = []
            for a in f32Values {
                for b in f32Values { out.append([f32Arg(a), f32Arg(b)]) }
            }
            return out
        }()
        for op in binaries {
            cases.append(
                (
                    "f32.\(op)", ["f32", "f32"],
                    "(f32.\(op) (local.get $p0) (local.get $p1))", binaryArgs
                ))
        }

        let unaries = ["abs", "neg", "ceil", "floor", "trunc", "nearest", "sqrt"]
        let unaryArgs = f32Values.map { [f32Arg($0)] }
        for op in unaries {
            cases.append(("f32.\(op)", ["f32"], "(f32.\(op) (local.get $p0))", unaryArgs))
        }

        // The two-operation superinstructions, which fuse into one handler and are
        // computed two-lane as well.
        let triples: [[Value]] = {
            var out: [[Value]] = []
            for a in f32Values {
                for b in f32Values { out.append([f32Arg(a), f32Arg(b), f32Arg(3.5)]) }
            }
            for c in f32Values { out.append([f32Arg(1.5), f32Arg(2.5), f32Arg(c)]) }
            return out
        }()
        for op1 in ["add", "sub", "mul"] {
            for op2 in ["add", "sub", "mul"] {
                cases.append(
                    (
                        "f32.\(op1).\(op2)", ["f32", "f32", "f32"],
                        "(f32.\(op2) (f32.\(op1) (local.get $p0) (local.get $p1)) (local.get $p2))",
                        triples
                    ))
            }
        }

        // Conversions into `f32`.
        let i32Args: [[Value]] =
            ([
                0, 1, 0x7FFF_FFFF, 0x8000_0000, 0xFFFF_FFFF, 0x0080_0001, 0x7FFF_FF81,
            ] as [UInt32]).map { [Value.i32($0)] }
        cases.append(("f32.convert_i32_s", ["i32"], "(f32.convert_i32_s (local.get $p0))", i32Args))
        cases.append(("f32.convert_i32_u", ["i32"], "(f32.convert_i32_u (local.get $p0))", i32Args))
        cases.append(("f32.reinterpret_i32", ["i32"], "(f32.reinterpret_i32 (local.get $p0))", i32Args))

        let i64Args: [[Value]] =
            ([
                0, 1, 0x7FFF_FFFF_FFFF_FFFF, 0x8000_0000_0000_0000, 0xFFFF_FFFF_FFFF_FFFF,
                0x0000_0001_0000_0001,
            ] as [UInt64]).map { [Value.i64($0)] }
        cases.append(("f32.convert_i64_s", ["i64"], "(f32.convert_i64_s (local.get $p0))", i64Args))
        cases.append(("f32.convert_i64_u", ["i64"], "(f32.convert_i64_u (local.get $p0))", i64Args))

        cases.append(
            (
                "f32.demote_f64", ["f64"], "(f32.demote_f64 (local.get $p0))",
                f64Values.map { [f64Arg($0)] }
            ))
        return cases.map { (name: $0.0, params: $0.1, expr: $0.2, args: $0.3) }
    }()

    @Test(arguments: f32Producers)
    func f32SlotHighHalfIsZero(
        _ producer: (name: String, params: [String], expr: String, args: [[Value]])
    ) throws {
        try Self.withInstances(Self.slotModule(producer.params, producer.expr)) { instance in
            // The control: an `f64` whose high 32 bits are not zero arrives in the
            // global's raw storage unchanged, so this channel does observe the whole
            // slot and a zero high half below is a real property of the `f32` write.
            let control = try #require(instance.exports[function: "control"])
            let pattern: UInt64 = 0xC0FF_EE00_1234_5678
            _ = try control([.f64(pattern)])
            #expect(try Self.rawSlot(instance, "h") == pattern, "the 64-bit slot is observable")

            let run = try #require(instance.exports[function: "run"])
            for args in producer.args {
                _ = try run(args)
                let slot = try Self.rawSlot(instance, "g")
                #expect(
                    slot >> 32 == 0,
                    "\(producer.name)\(args): slot high half is \(String(slot >> 32, radix: 16))")
            }
        }
    }

    /// The same property for a value that only ever passes *through* handlers: a
    /// parameter copy, a `select`, a global round trip and a memory round trip.
    @Test
    func f32SlotHighHalfIsZeroThroughMoves() throws {
        let wat = """
            (module
                (memory 1)
                (global $g (export "g") (mut f32) (f32.const 0))
                (func (export "run") (param $a f32) (param $b f32) (param $c i32)
                    (f32.store (i32.const 0) (local.get $a))
                    (global.set $g
                        (f32.add
                            (select (result f32) (local.get $a) (local.get $b) (local.get $c))
                            (f32.load (i32.const 0)))))
                (func (export "control") (param $x f64) (global.set $g (f32.const 0)))
            )
            """
        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            for a in Self.f32Values {
                for b in Self.f32Values {
                    for c in [0, 1] as [UInt32] {
                        _ = try run([.f32(a.bitPattern), .f32(b.bitPattern), .i32(c)])
                        #expect(try Self.rawSlot(instance, "g") >> 32 == 0)
                    }
                }
            }
        }
    }

    // MARK: - 2. `min` / `max`

    static func minMaxModule(_ type: String) -> String {
        """
        (module
            (func (export "min") (param $a \(type)) (param $b \(type)) (result \(type))
                (\(type).min (local.get $a) (local.get $b)))
            (func (export "max") (param $a \(type)) (param $b \(type)) (result \(type))
                (\(type).max (local.get $a) (local.get $b)))
        )
        """
    }

    @Test
    func f32MinMaxSemantics() throws {
        try Self.withInstances(Self.minMaxModule("f32")) { instance in
            let min = try #require(instance.exports[function: "min"])
            let max = try #require(instance.exports[function: "max"])
            func call(_ f: Function, _ a: Float32, _ b: Float32) throws -> Float32 {
                Float32(bitPattern: try f([.f32(a.bitPattern), .f32(b.bitPattern)])[0].f32)
            }

            // Signed zeros: -0 is below +0 for both, in both operand orders.
            #expect(try call(min, -0.0, 0.0).sign == .minus)
            #expect(try call(min, 0.0, -0.0).sign == .minus)
            #expect(try call(max, -0.0, 0.0).sign == .plus)
            #expect(try call(max, 0.0, -0.0).sign == .plus)
            #expect(try call(min, -0.0, -0.0).sign == .minus)
            #expect(try call(max, 0.0, 0.0).sign == .plus)

            // A NaN in either operand makes the result a NaN -- not the other
            // operand, which is what IEEE `minNum` (`FMINNM`) would return.
            let nans: [Float32] = [
                Float32(bitPattern: 0x7FC0_0000), Float32(bitPattern: 0xFFC0_0000),
                Float32(bitPattern: 0x7FA0_0000), Float32(bitPattern: 0x7F80_0001),
            ]
            for nan in nans {
                for other in Self.f32Values where !other.isNaN {
                    #expect(try call(min, nan, other).isNaN)
                    #expect(try call(min, other, nan).isNaN)
                    #expect(try call(max, nan, other).isNaN)
                    #expect(try call(max, other, nan).isNaN)
                }
                // A NaN result is always quiet, whatever the input's quiet bit.
                #expect(try call(min, nan, 1).bitPattern & 0x0040_0000 != 0)
                #expect(try call(max, nan, 1).bitPattern & 0x0040_0000 != 0)
            }

            // Ordinary ordering, including the infinities.
            for a in Self.f32Values where !a.isNaN {
                for b in Self.f32Values where !b.isNaN {
                    let lo = try call(min, a, b)
                    let hi = try call(max, a, b)
                    if a == b && a.isZero {
                        #expect(lo.sign == .minus || (a.sign == .plus && b.sign == .plus))
                        #expect(hi.sign == .plus || (a.sign == .minus && b.sign == .minus))
                    } else {
                        #expect(lo == Swift.min(a, b))
                        #expect(hi == Swift.max(a, b))
                    }
                }
            }
        }
    }

    @Test
    func f64MinMaxSemantics() throws {
        try Self.withInstances(Self.minMaxModule("f64")) { instance in
            let min = try #require(instance.exports[function: "min"])
            let max = try #require(instance.exports[function: "max"])
            func call(_ f: Function, _ a: Float64, _ b: Float64) throws -> Float64 {
                Float64(bitPattern: try f([.f64(a.bitPattern), .f64(b.bitPattern)])[0].f64)
            }
            #expect(try call(min, -0.0, 0.0).sign == .minus)
            #expect(try call(min, 0.0, -0.0).sign == .minus)
            #expect(try call(max, -0.0, 0.0).sign == .plus)
            #expect(try call(max, 0.0, -0.0).sign == .plus)

            let nans: [Float64] = [
                Float64(bitPattern: 0x7FF8_0000_0000_0000),
                Float64(bitPattern: 0xFFF8_0000_0000_0000),
                Float64(bitPattern: 0x7FF4_0000_0000_0000),
                Float64(bitPattern: 0x7FF0_0000_0000_0001),
            ]
            for nan in nans {
                for other in Self.f64Values where !other.isNaN {
                    #expect(try call(min, nan, other).isNaN)
                    #expect(try call(min, other, nan).isNaN)
                    #expect(try call(max, nan, other).isNaN)
                    #expect(try call(max, other, nan).isNaN)
                }
                #expect(try call(min, nan, 1).bitPattern & 0x0008_0000_0000_0000 != 0)
                #expect(try call(max, nan, 1).bitPattern & 0x0008_0000_0000_0000 != 0)
            }

            for a in Self.f64Values where !a.isNaN {
                for b in Self.f64Values where !b.isNaN {
                    if a == b && a.isZero { continue }
                    #expect(try call(min, a, b) == Swift.min(a, b))
                    #expect(try call(max, a, b) == Swift.max(a, b))
                }
            }
        }
    }

    // MARK: - 3. `trunc` boundaries

    /// One trapping conversion, with the exact values on either side of both of its
    /// boundaries.
    struct TruncCase {
        let op: String  // e.g. "i32.trunc_f32_s"
        let source: String  // "f32" / "f64"
        let result: String  // "i32" / "i64"
        /// `(argument, expected result)` -- the extreme values that must convert.
        let inRange: [(Value, UInt64)]
        /// Values that must trap with `integer overflow`.
        let overflow: [Value]
    }

    static func f32(_ bits: UInt32) -> Value { .f32(bits) }
    static func f32(_ v: Float32) -> Value { .f32(v.bitPattern) }
    static func f64(_ v: Float64) -> Value { .f64(v.bitPattern) }

    static let truncCases: [TruncCase] = [
        // f32 -> i32. The f32 grid steps by 128 below 2^31 and by 256 above, so the
        // last representable value inside the range is 2147483520 and the first
        // outside is 2^31 exactly; on the negative side -2^31 is exact and the next
        // f32 below it is -2147483904.
        TruncCase(
            op: "i32.trunc_f32_s", source: "f32", result: "i32",
            inRange: [
                (f32(Float32(2147483520.0)), 2_147_483_520),
                (f32(Float32(-2147483648.0)), UInt64(UInt32(bitPattern: Int32.min))),
                (f32(Float32(-0.9)), 0), (f32(Float32(0.9)), 0),
            ],
            overflow: [f32(Float32(2147483648.0)), f32(Float32(-2147483904.0)), f32(Float32.infinity), f32(-Float32.infinity)]),
        TruncCase(
            op: "i32.trunc_f32_u", source: "f32", result: "i32",
            inRange: [
                (f32(Float32(4294967040.0)), 4_294_967_040),
                (f32(Float32(-0.9)), 0), (f32(Float32(0.0)), 0),
            ],
            overflow: [f32(Float32(4294967296.0)), f32(Float32(-1.0)), f32(Float32.infinity), f32(-Float32.infinity)]),
        TruncCase(
            op: "i64.trunc_f32_s", source: "f32", result: "i64",
            inRange: [
                (f32(Float32(9223371487098961920.0)), 9_223_371_487_098_961_920),
                (f32(Float32(-9223372036854775808.0)), UInt64(bitPattern: Int64.min)),
            ],
            overflow: [
                f32(Float32(9223372036854775808.0)), f32(Float32(-9223373136366403584.0)),
                f32(Float32.infinity), f32(-Float32.infinity),
            ]),
        TruncCase(
            op: "i64.trunc_f32_u", source: "f32", result: "i64",
            inRange: [
                (f32(Float32(18446742974197923840.0)), 18_446_742_974_197_923_840),
                (f32(Float32(-0.9)), 0),
            ],
            overflow: [
                f32(Float32(18446744073709551616.0)), f32(Float32(-1.0)),
                f32(Float32.infinity), f32(-Float32.infinity),
            ]),
        // f64 -> i32: the boundary values are exactly representable, and the open
        // interval reaches down to -2147483648.999...
        TruncCase(
            op: "i32.trunc_f64_s", source: "f64", result: "i32",
            inRange: [
                (f64(2147483647.0), 2_147_483_647), (f64(2147483647.999), 2_147_483_647),
                (f64(-2147483648.0), UInt64(UInt32(bitPattern: Int32.min))),
                (f64(-2147483648.999), UInt64(UInt32(bitPattern: Int32.min))),
            ],
            overflow: [f64(2147483648.0), f64(-2147483649.0), f64(.infinity), f64(-.infinity)]),
        TruncCase(
            op: "i32.trunc_f64_u", source: "f64", result: "i32",
            inRange: [
                (f64(4294967295.0), 4_294_967_295), (f64(4294967295.999), 4_294_967_295),
                (f64(-0.999), 0),
            ],
            overflow: [f64(4294967296.0), f64(-1.0), f64(.infinity), f64(-.infinity)]),
        TruncCase(
            op: "i64.trunc_f64_s", source: "f64", result: "i64",
            inRange: [
                (f64(9223372036854774784.0), 9_223_372_036_854_774_784),
                (f64(-9223372036854775808.0), UInt64(bitPattern: Int64.min)),
            ],
            overflow: [
                f64(9223372036854775808.0), f64(-9223372036854777856.0),
                f64(.infinity), f64(-.infinity),
            ]),
        TruncCase(
            op: "i64.trunc_f64_u", source: "f64", result: "i64",
            inRange: [
                (f64(18446744073709549568.0), 18_446_744_073_709_549_568),
                (f64(-0.999), 0),
            ],
            overflow: [
                f64(18446744073709551616.0), f64(-1.0), f64(.infinity), f64(-.infinity),
            ]),
    ]

    @Test(arguments: truncCases)
    func truncTrapsAtTheExactBoundaries(_ c: TruncCase) throws {
        let wat = """
            (module
                (func (export "run") (param $x \(c.source)) (result \(c.result))
                    (\(c.op) (local.get $x)))
                (func (export "sat") (param $x \(c.source)) (result \(c.result))
                    (\(c.op.replacingOccurrences(of: ".trunc_", with: ".trunc_sat_")) (local.get $x)))
            )
            """
        try Self.withInstances(wat) { instance in
            let run = try #require(instance.exports[function: "run"])
            let sat = try #require(instance.exports[function: "sat"])
            func bits(_ v: Value) -> UInt64 {
                c.result == "i32" ? UInt64(v.i32) : v.i64
            }
            for (arg, expected) in c.inRange {
                #expect(bits(try run([arg])[0]) == expected, "\(c.op)(\(arg))")
                // Inside the range the saturating form agrees exactly.
                #expect(bits(try sat([arg])[0]) == expected, "sat \(c.op)(\(arg))")
            }
            for arg in c.overflow {
                #expect(throws: Trap.self) { _ = try run([arg]) }
                do {
                    _ = try run([arg])
                } catch let trap as Trap {
                    #expect("\(trap.reason)" == "integer overflow", "\(c.op)(\(arg)): \(trap)")
                }
                // The saturating form clamps instead of trapping.
                _ = try sat([arg])
            }
            // NaN is the other trap, and the saturating form turns it into zero.
            let nan: Value = c.source == "f32" ? .f32(0x7FC0_0000) : .f64(0x7FF8_0000_0000_0000)
            let signalingNaN: Value = c.source == "f32" ? .f32(0x7F80_0001) : .f64(0x7FF0_0000_0000_0001)
            for arg in [nan, signalingNaN] {
                do {
                    _ = try run([arg])
                    Issue.record("\(c.op)(\(arg)) did not trap")
                } catch let trap as Trap {
                    #expect("\(trap.reason)" == "invalid conversion to integer", "\(c.op)(\(arg)): \(trap)")
                }
                #expect(bits(try sat([arg])[0]) == 0, "sat \(c.op)(NaN)")
            }
        }
    }

    /// The saturating forms clamp to the destination's extremes rather than trapping,
    /// which is the property the single `FCVTZS`/`FCVTZU` provides in hardware.
    @Test
    func truncSatClampsToTheExtremes() throws {
        let wat = """
            (module
                (func (export "i32s") (param $x f64) (result i32) (i32.trunc_sat_f64_s (local.get $x)))
                (func (export "i32u") (param $x f64) (result i32) (i32.trunc_sat_f64_u (local.get $x)))
                (func (export "i64s") (param $x f64) (result i64) (i64.trunc_sat_f64_s (local.get $x)))
                (func (export "i64u") (param $x f64) (result i64) (i64.trunc_sat_f64_u (local.get $x)))
            )
            """
        try Self.withInstances(wat) { instance in
            let i32s = try #require(instance.exports[function: "i32s"])
            let i32u = try #require(instance.exports[function: "i32u"])
            let i64s = try #require(instance.exports[function: "i64s"])
            let i64u = try #require(instance.exports[function: "i64u"])
            #expect(try i32s([Self.f64(.infinity)])[0].i32 == UInt32(bitPattern: Int32.max))
            #expect(try i32s([Self.f64(-.infinity)])[0].i32 == UInt32(bitPattern: Int32.min))
            #expect(try i32u([Self.f64(.infinity)])[0].i32 == UInt32.max)
            #expect(try i32u([Self.f64(-.infinity)])[0].i32 == 0)
            #expect(try i32u([Self.f64(-1.5)])[0].i32 == 0)
            #expect(try i64s([Self.f64(.infinity)])[0].i64 == UInt64(bitPattern: Int64.max))
            #expect(try i64s([Self.f64(-.infinity)])[0].i64 == UInt64(bitPattern: Int64.min))
            #expect(try i64u([Self.f64(.infinity)])[0].i64 == UInt64.max)
            #expect(try i64u([Self.f64(-.infinity)])[0].i64 == 0)
        }
    }
}
