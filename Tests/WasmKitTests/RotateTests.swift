import Testing
import WAT

@_spi(OnlyForCLI) @testable import WasmKit

/// Tests for `i32.rotl` / `i32.rotr` / `i64.rotl` / `i64.rotr`.
///
/// The handlers spell the rotate as a *masked* funnel shift
/// (`(x &<< n) | (x &>> ((0 &- n) & (bitWidth - 1)))`) so that LLVM recognises
/// it as `fshl`/`fshr` and emits a single `ror`/`rorv`. That spelling relies on
/// the masking shift operators for its edge cases, so the interesting rotate
/// amounts are exactly the ones where a shift by `bitWidth` would appear in the
/// naive spelling: `n == 0`, `n == bitWidth`, `n == bitWidth + 1`,
/// `n == 2 * bitWidth - 1`, and amounts with the high bit set (a negative
/// `i32`/`i64` operand seen as unsigned).
///
/// Wasm defines the rotate amount modulo the operand width, so every case below
/// is checked against an independent reference that does the reduction first.
@Suite
struct RotateTests {

    // MARK: - Reference implementation

    /// `rotl` computed the long way: reduce modulo the width, then special-case
    /// the zero shift instead of relying on any shift-by-width behaviour.
    static func referenceRotl<T: FixedWidthInteger & UnsignedInteger>(_ x: T, _ n: T) -> T {
        let s = Int(n % T(T.bitWidth))
        if s == 0 { return x }
        return (x << s) | (x >> (T.bitWidth - s))
    }

    static func referenceRotr<T: FixedWidthInteger & UnsignedInteger>(_ x: T, _ n: T) -> T {
        let s = Int(n % T(T.bitWidth))
        if s == 0 { return x }
        return (x >> s) | (x << (T.bitWidth - s))
    }

    // MARK: - Inputs

    static let i32Values: [UInt32] = [
        0, 1, 2, 0x8000_0000, 0xFFFF_FFFF, 0x1234_5678, 0xDEAD_BEEF, 0x0000_00FF,
        0xFF00_0000, 0xAAAA_AAAA, 0x5555_5555,
    ]

    /// `0`, `width`, `width + 1`, `2 * width - 1`, the powers of two around the
    /// width, and the amounts whose top bit is set (i.e. a negative operand).
    static let i32Amounts: [UInt32] = [
        0, 1, 7, 31, 32, 33, 63, 64, 65, 127,
        0x8000_0000,  // Int32.min as unsigned: % 32 == 0
        0x8000_0001,
        0xFFFF_FFE0,  // -32
        0xFFFF_FFFF,  // -1: % 32 == 31
    ]

    static let i64Values: [UInt64] = [
        0, 1, 2, 0x8000_0000_0000_0000, 0xFFFF_FFFF_FFFF_FFFF,
        0x0123_4567_89AB_CDEF, 0xDEAD_BEEF_CAFE_BABE, 0x0000_0000_FFFF_FFFF,
        0xAAAA_AAAA_AAAA_AAAA, 0x5555_5555_5555_5555,
    ]

    static let i64Amounts: [UInt64] = [
        0, 1, 7, 63, 64, 65, 127, 128, 129, 255,
        0x8000_0000_0000_0000,  // Int64.min as unsigned: % 64 == 0
        0x8000_0000_0000_0001,
        0xFFFF_FFFF_FFFF_FFC0,  // -64
        0xFFFF_FFFF_FFFF_FFFF,  // -1: % 64 == 63
    ]

    // MARK: - The Swift helpers used by the handlers and by constant folding

    @Test
    func swiftRotl32() {
        for x in Self.i32Values {
            for n in Self.i32Amounts {
                #expect(x.rotl(n) == Self.referenceRotl(x, n), "i32 rotl \(x), \(n)")
            }
        }
    }

    @Test
    func swiftRotr32() {
        for x in Self.i32Values {
            for n in Self.i32Amounts {
                #expect(x.rotr(n) == Self.referenceRotr(x, n), "i32 rotr \(x), \(n)")
            }
        }
    }

    @Test
    func swiftRotl64() {
        for x in Self.i64Values {
            for n in Self.i64Amounts {
                #expect(x.rotl(n) == Self.referenceRotl(x, n), "i64 rotl \(x), \(n)")
            }
        }
    }

    @Test
    func swiftRotr64() {
        for x in Self.i64Values {
            for n in Self.i64Amounts {
                #expect(x.rotr(n) == Self.referenceRotr(x, n), "i64 rotr \(x), \(n)")
            }
        }
    }

    /// `rotl(x, n)` and `rotr(x, width - n)` must agree for every reduced `n`.
    @Test
    func rotlRotrAreInverses() {
        for x in Self.i32Values {
            for n in Self.i32Amounts {
                #expect(x.rotl(n).rotr(n) == x, "i32 rotl/rotr round-trip \(x), \(n)")
                #expect(x.rotl(n) == x.rotr(32 &- (n % 32)), "i32 rotl/rotr mirror \(x), \(n)")
            }
        }
        for x in Self.i64Values {
            for n in Self.i64Amounts {
                #expect(x.rotl(n).rotr(n) == x, "i64 rotl/rotr round-trip \(x), \(n)")
                #expect(x.rotl(n) == x.rotr(64 &- (n % 64)), "i64 rotl/rotr mirror \(x), \(n)")
            }
        }
    }

    // MARK: - Through the VM, in both threading models

    static let module = """
        (module
            (func (export "i32_rotl") (param i32 i32) (result i32)
                (i32.rotl (local.get 0) (local.get 1)))
            (func (export "i32_rotr") (param i32 i32) (result i32)
                (i32.rotr (local.get 0) (local.get 1)))
            (func (export "i64_rotl") (param i64 i64) (result i64)
                (i64.rotl (local.get 0) (local.get 1)))
            (func (export "i64_rotr") (param i64 i64) (result i64)
                (i64.rotr (local.get 0) (local.get 1)))
        )
        """

    @Test(arguments: [EngineConfiguration.ThreadingModel.direct, .token])
    func executeRotates(_ model: EngineConfiguration.ThreadingModel) throws {
        let parsed = try parseWasm(bytes: wat2wasm(Self.module))
        let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: model)))
        let instance = try parsed.instantiate(store: store)

        let rotl32 = try #require(instance.exports[function: "i32_rotl"])
        let rotr32 = try #require(instance.exports[function: "i32_rotr"])
        for x in Self.i32Values {
            for n in Self.i32Amounts {
                let args: [Value] = [.i32(x), .i32(n)]
                #expect(
                    try rotl32(args) == [.i32(Self.referenceRotl(x, n))],
                    "i32.rotl \(x), \(n) [\(model)]")
                #expect(
                    try rotr32(args) == [.i32(Self.referenceRotr(x, n))],
                    "i32.rotr \(x), \(n) [\(model)]")
            }
        }

        let rotl64 = try #require(instance.exports[function: "i64_rotl"])
        let rotr64 = try #require(instance.exports[function: "i64_rotr"])
        for x in Self.i64Values {
            for n in Self.i64Amounts {
                let args: [Value] = [.i64(x), .i64(n)]
                #expect(
                    try rotl64(args) == [.i64(Self.referenceRotl(x, n))],
                    "i64.rotl \(x), \(n) [\(model)]")
                #expect(
                    try rotr64(args) == [.i64(Self.referenceRotr(x, n))],
                    "i64.rotr \(x), \(n) [\(model)]")
            }
        }
    }
}
