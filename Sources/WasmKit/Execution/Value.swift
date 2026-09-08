import struct WasmTypes.ReferenceType
import enum WasmTypes.ValueType

/// > Note:
/// <https://webassembly.github.io/spec/core/syntax/types.html#value-types>

public typealias ReferenceType = WasmTypes.ReferenceType

extension Value {
    func maybeAddressOffset(_ isMemory64: Bool) -> UInt64? {
        switch (isMemory64, self) {
        case (true, .i64(let value)): return value
        case (false, .i32(let value)): return UInt64(value)
        default: return nil
        }
    }
}

// Integers
/// > Note:
/// <https://webassembly.github.io/spec/core/syntax/values.html#integers>

/// Integer value types
enum IntValueType {
    /// 32-bit signed or unsigned integer.
    case i32
    /// 64-bit signed or unsigned integer.
    case i64
}

protocol RawUnsignedInteger: FixedWidthInteger & UnsignedInteger {
    associatedtype Signed: RawSignedInteger where Signed.Unsigned == Self
    init(bitPattern: Signed)
}

protocol RawSignedInteger: FixedWidthInteger & SignedInteger {
    associatedtype Unsigned: RawUnsignedInteger where Unsigned.Signed == Self
    init(bitPattern: Unsigned)
}

extension UInt8: RawUnsignedInteger {
    typealias Signed = Int8
}

extension UInt16: RawUnsignedInteger {
    typealias Signed = Int16
}

extension UInt32: RawUnsignedInteger {
    typealias Signed = Int32
}

extension UInt64: RawUnsignedInteger {
    typealias Signed = Int64
}

extension Int8: RawSignedInteger {}
extension Int16: RawSignedInteger {}
extension Int32: RawSignedInteger {}
extension Int64: RawSignedInteger {}

extension RawUnsignedInteger {
    var signed: Signed {
        .init(bitPattern: self)
    }
}

extension RawSignedInteger {
    var unsigned: Unsigned {
        .init(bitPattern: self)
    }
}

// Floating-Point
/// > Note:
/// <https://webassembly.github.io/spec/core/syntax/values.html#floating-point>

/// Floating-point value types
enum FloatValueType {
    /// 32-bit IEEE 754 floating-point number.
    case f32
    /// 64-bit IEEE 754 floating-point number.
    case f64
}

extension RawUnsignedInteger {
    // FIXME: shouldn't use arrays with potential heap allocations for this
    var littleEndianBytes: [UInt8] {
        withUnsafeBytes(of: littleEndian) { Array($0) }
    }
}

extension ValueType {
    static func addressType(isMemory64: Bool) -> ValueType {
        return isMemory64 ? .i64 : .i32
    }
}

// MARK: Arithmetic

extension FixedWidthInteger {
    func add(_ other: Self) -> Self { self &+ other }
    func sub(_ other: Self) -> Self { self &- other }
    func mul(_ other: Self) -> Self { self &* other }
    func eq(_ other: Self) -> UInt32 { self == other ? 1 : 0 }
    func ne(_ other: Self) -> UInt32 { self == other ? 0 : 1 }
    func and(_ other: Self) -> Self { self & other }
    func or(_ other: Self) -> Self { self | other }
    func xor(_ other: Self) -> Self { self ^ other }

    var clz: Self { Self(leadingZeroBitCount) }
    var ctz: Self { Self(trailingZeroBitCount) }
    var popcnt: Self { Self(nonzeroBitCount) }
    var eqz: UInt32 { self == 0 ? 1 : 0 }
}

extension RawUnsignedInteger {
    func ltS(_ other: Self) -> UInt32 { self.signed < other.signed ? 1 : 0 }
    func ltU(_ other: Self) -> UInt32 { self < other ? 1 : 0 }
    func gtS(_ other: Self) -> UInt32 { self.signed > other.signed ? 1 : 0 }
    func gtU(_ other: Self) -> UInt32 { self > other ? 1 : 0 }
    func leS(_ other: Self) -> UInt32 { self.signed <= other.signed ? 1 : 0 }
    func leU(_ other: Self) -> UInt32 { self <= other ? 1 : 0 }
    func geS(_ other: Self) -> UInt32 { self.signed >= other.signed ? 1 : 0 }
    func geU(_ other: Self) -> UInt32 { self >= other ? 1 : 0 }

    func shl(_ other: Self) -> Self {
        let shift = other % Self(Self.bitWidth)
        return self << shift
    }
    func shrS(_ other: Self) -> Self {
        let shift = other % Self(Self.bitWidth)
        return (self.signed >> shift).unsigned
    }
    func shrU(_ other: Self) -> Self {
        let shift = other % Self(Self.bitWidth)
        return self >> shift
    }
    // NOTE: `rotl`/`rotr` are spelled as the *masked* funnel-shift idiom
    // `(x &<< n) | (x &>> ((0 &- n) & (bitWidth - 1)))` because that is the
    // form LLVM recognises as `fshl`/`fshr` and lowers to a single `ror`/`rorv`
    // on arm64 (and `rol`/`ror` on x86).
    //
    // The obvious spelling `self << shift | self >> (Self(bitWidth) - shift)`
    // uses Swift's *smart* shifts, which are defined to produce 0 when the
    // shift amount is >= bitWidth. For `shift == 0` the right operand is
    // exactly `bitWidth`, so the compiler has to materialise that case with a
    // `tst`/`csel` pair and the funnel-shift pattern never forms: the handler
    // costs six instructions for the rotate instead of two.
    //
    // Wasm defines the rotate amount modulo the width (`i32.rotl` masks with
    // 31, `i64.rotl` with 63), which is exactly what `& (bitWidth - 1)` does,
    // and `&<<`/`&>>` are the masking shifts, so `n == 0`, `n == bitWidth`,
    // `n > bitWidth` and "negative as unsigned" all fall out correctly.
    func rotl(_ other: Self) -> Self {
        let mask = Self(Self.bitWidth - 1)
        let shift = other & mask
        return self &<< shift | self &>> ((0 &- shift) & mask)
    }
    func rotr(_ other: Self) -> Self {
        let mask = Self(Self.bitWidth - 1)
        let shift = other & mask
        return self &>> shift | self &<< ((0 &- shift) & mask)
    }

    func divS(_ other: Self) throws -> Self {
        if _slowPath(other == 0) { throw Trap(.integerDividedByZero) }
        let (signed, overflow) = signed.dividedReportingOverflow(by: other.signed)
        guard !overflow else { throw Trap(.integerOverflow) }
        return signed.unsigned
    }
    func divU(_ other: Self) throws -> Self {
        if _slowPath(other == 0) { throw Trap(.integerDividedByZero) }
        let (unsigned, overflow) = dividedReportingOverflow(by: other)
        guard !overflow else { throw Trap(.integerOverflow) }
        return unsigned
    }
    func remS(_ other: Self) throws -> Self {
        if _slowPath(other == 0) { throw Trap(.integerDividedByZero) }
        let (signed, overflow) = signed.remainderReportingOverflow(dividingBy: other.signed)
        guard !overflow else { return 0 }
        return signed.unsigned
    }
    func remU(_ other: Self) throws -> Self {
        if _slowPath(other == 0) { throw Trap(.integerDividedByZero) }
        let (unsigned, overflow) = remainderReportingOverflow(dividingBy: other)
        guard !overflow else { throw Trap(.integerOverflow) }
        return unsigned
    }
}

extension UInt32 {
    var extendI32S: UInt64 {
        return UInt64(bitPattern: Int64(signed))
    }
    var extendI32U: UInt64 {
        return UInt64(self)
    }
    var convertToF32S: Float32 { Float32(signed) }
    var convertToF32U: Float32 { Float32(self) }
    var convertToF64S: Float64 { Float64(signed) }
    var convertToF64U: Float64 { Float64(self) }
    var reinterpretToF32: Float32 { Float32(bitPattern: self) }
}

extension RawUnsignedInteger {
    var extend8S: Self {
        return Self(bitPattern: Self.Signed(Int8(truncatingIfNeeded: self)))
    }
    var extend16S: Self {
        return Self(bitPattern: Self.Signed(Int16(truncatingIfNeeded: self)))
    }
}

extension UInt64 {
    var extend32S: UInt64 {
        return UInt64(bitPattern: Int64(Int32(truncatingIfNeeded: self)))
    }
    var convertToF32S: Float32 { Float32(signed) }
    var convertToF32U: Float32 { Float32(self) }
    var convertToF64S: Float64 { Float64(signed) }
    var convertToF64U: Float64 { Float64(self) }
    var reinterpretToF64: Float64 { Float64(bitPattern: self) }
}

extension UInt64 {
    var wrap: UInt32 {
        return UInt32(truncatingIfNeeded: self)
    }
}

// MARK: - LLVM floating-point intrinsics
//
// Wasm's `min`/`max` are IEEE 754-2019 `minimum`/`maximum`: the result is a NaN when
// either operand is a NaN (payload left nondeterministic by the spec), and `-0.0` is
// ordered below `+0.0`. That is exactly `llvm.minimum`/`llvm.maximum`, which AArch64
// selects as a single `FMIN`/`FMAX` and WebAssembly as `f{32,64}.min`/`.max`.
//
// Likewise `trunc_sat` is exactly `llvm.fptosi.sat`/`llvm.fptoui.sat` -- NaN to zero,
// out-of-range clamped to the destination's bounds -- which AArch64 selects as a single
// `FCVTZS`/`FCVTZU`.
//
// Swift has no surface syntax for either family, so they are declared here by symbol
// name: a name of the form `llvm.<intrinsic>.<mangled types>` with a matching signature
// *is* the intrinsic to LLVM, whatever front end emitted the call. Writing the same
// semantics in Swift instead does not work: the optimizer keeps the comparison chain and
// the NaN fix-up, and outlines them, which is where `f64Min`'s 24-instruction handler
// with a native frame and a `bl` came from, and where `trunc_sat`'s 33 came from
// (`.track/issues/043`). These are the only declarations of their kind in WasmKit; each
// has a one-line Swift wrapper below so no call site names an intrinsic directly.
@_silgen_name("llvm.minimum.f32") private func _llvmMinimumF32(_ a: Float32, _ b: Float32) -> Float32
@_silgen_name("llvm.maximum.f32") private func _llvmMaximumF32(_ a: Float32, _ b: Float32) -> Float32
@_silgen_name("llvm.minimum.f64") private func _llvmMinimumF64(_ a: Float64, _ b: Float64) -> Float64
@_silgen_name("llvm.maximum.f64") private func _llvmMaximumF64(_ a: Float64, _ b: Float64) -> Float64
// The two-lane forms bind the vector intrinsic only where Swift passes and returns
// `SIMD2<Float32>` in a single vector register (AArch64); on x86_64 the Swift ABI returns it
// indirectly and the LLVM verifier rejects the declaration ("Intrinsic has incorrect return
// type"), so those targets compute lane 0 with the scalar intrinsic and keep lane 1 zero.
#if arch(arm64)
    @_silgen_name("llvm.minimum.v2f32") private func _llvmMinimumF32x2(_ a: SIMD2<Float32>, _ b: SIMD2<Float32>) -> SIMD2<Float32>
    @_silgen_name("llvm.maximum.v2f32") private func _llvmMaximumF32x2(_ a: SIMD2<Float32>, _ b: SIMD2<Float32>) -> SIMD2<Float32>
#else
    @inline(__always) private func _llvmMinimumF32x2(_ a: SIMD2<Float32>, _ b: SIMD2<Float32>) -> SIMD2<Float32> {
        SIMD2(_llvmMinimumF32(a.x, b.x), 0)
    }
    @inline(__always) private func _llvmMaximumF32x2(_ a: SIMD2<Float32>, _ b: SIMD2<Float32>) -> SIMD2<Float32> {
        SIMD2(_llvmMaximumF32(a.x, b.x), 0)
    }
#endif

@_silgen_name("llvm.fptosi.sat.i32.f32") private func _llvmFPToSISatI32F32(_ a: Float32) -> Int32
@_silgen_name("llvm.fptoui.sat.i32.f32") private func _llvmFPToUISatI32F32(_ a: Float32) -> UInt32
@_silgen_name("llvm.fptosi.sat.i64.f32") private func _llvmFPToSISatI64F32(_ a: Float32) -> Int64
@_silgen_name("llvm.fptoui.sat.i64.f32") private func _llvmFPToUISatI64F32(_ a: Float32) -> UInt64
@_silgen_name("llvm.fptosi.sat.i32.f64") private func _llvmFPToSISatI32F64(_ a: Float64) -> Int32
@_silgen_name("llvm.fptoui.sat.i32.f64") private func _llvmFPToUISatI32F64(_ a: Float64) -> UInt32
@_silgen_name("llvm.fptosi.sat.i64.f64") private func _llvmFPToSISatI64F64(_ a: Float64) -> Int64
@_silgen_name("llvm.fptoui.sat.i64.f64") private func _llvmFPToUISatI64F64(_ a: Float64) -> UInt64

extension FloatingPoint {
    func add(_ other: Self) -> Self { self + other }
    func sub(_ other: Self) -> Self { self - other }
    func mul(_ other: Self) -> Self { self * other }
    func div(_ other: Self) -> Self { self / other }
    func copySign(_ other: Self) -> Self {
        return sign == other.sign ? self : -self
    }
    func eq(_ other: Self) -> UInt32 { self == other ? 1 : 0 }
    func ne(_ other: Self) -> UInt32 { self == other ? 0 : 1 }
    func lt(_ other: Self) -> UInt32 { self < other ? 1 : 0 }
    func gt(_ other: Self) -> UInt32 { self > other ? 1 : 0 }
    func le(_ other: Self) -> UInt32 { self <= other ? 1 : 0 }
    func ge(_ other: Self) -> UInt32 { self >= other ? 1 : 0 }

    var abs: Self { Swift.abs(self) }
    var neg: Self { -self }
    var ceil: Self { self.rounded(.up) }
    var floor: Self { self.rounded(.down) }
    var trunc: Self { self.rounded(.towardZero) }
    var nearest: Self { self.rounded(.toNearestOrEven) }
    var sqrt: Self { self.squareRoot() }
}

// Wasm `min`/`max`, one instruction each. Declared on the concrete types rather than on
// `FloatingPoint` so that the intrinsic is reachable; there is deliberately no generic
// fallback, so a new caller either uses one of these or fails to compile rather than
// silently getting different NaN and signed-zero behaviour.
extension Float32 {
    func min(_ other: Float32) -> Float32 { _llvmMinimumF32(self, other) }
    func max(_ other: Float32) -> Float32 { _llvmMaximumF32(self, other) }
}
extension Float64 {
    func min(_ other: Float64) -> Float64 { _llvmMinimumF64(self, other) }
    func max(_ other: Float64) -> Float64 { _llvmMaximumF64(self, other) }
}

/// `f32` arithmetic performed on the whole 64-bit stack slot at once.
///
/// An `f32` slot holds the value in its low 32 bits and zero in its high 32 bits (the
/// `UntypedValue` invariant), which read as a `SIMD2<Float32>` is exactly
/// `(value, +0.0)`. Every operation below maps `+0.0` -- or the pair `(+0.0, +0.0)` --
/// back to `+0.0`, so lane 1 of the result is `+0.0` again and the invariant holds by
/// construction. The point is that the slot is then loaded, computed and stored entirely
/// in the FP register file (`ldr d`, `f….2s`, `str d`), with no `fmov wN, sN` to
/// zero-extend a 32-bit result into the 8-byte slot: that crossing costs 3-4 cycles and
/// only 2 of a P core's 4 FP units can do it (Apple Silicon CPU Optimization Guide
/// §5.5.2 and §A.5 class MV2GP; `.track/issues/043`).
///
/// `div` and `neg` are deliberately *not* here: `+0.0 / +0.0` is a NaN and `-(+0.0)` is
/// `-0.0`, either of which would leave non-zero bits in the slot's high half.
///
/// The two-lane form pays off only where a 64-bit vector operand can be loaded and operated
/// on directly (AArch64 `ldr d` + `f….2s`). On x86_64, SSE packed operations cannot fold an
/// 8-byte memory operand, so every operand becomes its own load and `matrix-mul` lost 29%
/// (`.track/issues/037`); there the helpers compute lane 0 as a scalar (memory-foldable
/// `mulss`) and rebuild the `(value, +0.0)` pair, which keeps the slot invariant identical.
#if arch(arm64)
    extension SIMD2 where Scalar == Float32 {
        func add(_ other: Self) -> Self { self + other }
        func sub(_ other: Self) -> Self { self - other }
        func mul(_ other: Self) -> Self { self * other }
        func min(_ other: Self) -> Self { _llvmMinimumF32x2(self, other) }
        func max(_ other: Self) -> Self { _llvmMaximumF32x2(self, other) }
        var sqrt: Self { self.squareRoot() }
        var ceil: Self { self.rounded(.up) }
        var floor: Self { self.rounded(.down) }
        var trunc: Self { self.rounded(.towardZero) }
        var nearest: Self { self.rounded(.toNearestOrEven) }
    }

    /// `i32 -> f32` conversion on the whole slot, for the same reason: an `i32` slot is
    /// `(value, 0)`, both lanes convert, and lane 1 of the result is `+0.0`.
    extension SIMD2 where Scalar == UInt32 {
        var convertToF32S: SIMD2<Float32> { SIMD2<Float32>(SIMD2<Int32>(truncatingIfNeeded: self)) }
        var convertToF32U: SIMD2<Float32> { SIMD2<Float32>(self) }
    }
#else
    extension SIMD2 where Scalar == Float32 {
        // Spelled through the integer bit pattern so LLVM keeps the scalar op (memory-foldable
        // `mulss`) and stores the zero-extended bits with one integer store, instead of
        // re-vectorising `(v, 0)` into a two-load `mulps`.
        @inline(__always) private static func lane0(_ v: Float32) -> Self {
            unsafeBitCast(UInt64(v.bitPattern), to: Self.self)
        }
        func add(_ other: Self) -> Self { Self.lane0(x + other.x) }
        func sub(_ other: Self) -> Self { Self.lane0(x - other.x) }
        func mul(_ other: Self) -> Self { Self.lane0(x * other.x) }
        func min(_ other: Self) -> Self { Self.lane0(_llvmMinimumF32(x, other.x)) }
        func max(_ other: Self) -> Self { Self.lane0(_llvmMaximumF32(x, other.x)) }
        var sqrt: Self { Self.lane0(x.squareRoot()) }
        var ceil: Self { Self.lane0(x.rounded(.up)) }
        var floor: Self { Self.lane0(x.rounded(.down)) }
        var trunc: Self { Self.lane0(x.rounded(.towardZero)) }
        var nearest: Self { Self.lane0(x.rounded(.toNearestOrEven)) }
    }

    extension SIMD2 where Scalar == UInt32 {
        var convertToF32S: SIMD2<Float32> { SIMD2<Float32>(Float32(Int32(truncatingIfNeeded: x)), 0) }
        var convertToF32U: SIMD2<Float32> { SIMD2<Float32>(Float32(x), 0) }
    }
#endif

/// The `trunc_s`/`trunc_u` family: round toward zero, trapping on NaN and outside the
/// destination's range.
///
/// The conversion itself is the *saturating* one, which is a single `FCVTZS`/`FCVTZU`
/// and cannot fault; the range check in front of it has already excluded every input
/// that would saturate, so the two agree on the whole accepted range. Written the other
/// way round -- `Int32(value)` after the check -- Swift's own precondition survives the
/// optimizer and leaves a reachable `brk` in the handler.
@inline(__always)
func wasmTruncating<Source: BinaryFloatingPoint, Result: FixedWidthInteger>(
    _ value: Source,
    lowerBound: Source, upperBound: Source,
    saturating convert: (Source) -> Result,
    into store: (Result) -> Void
) -> ConversionTrap? {
    // A NaN compares false here too, so the accepted range is one `fcmp` + `fccmp` and a
    // single conditional branch, and the cold path decides which of the two traps it is.
    // The NaN test is spelled as a comparison rather than `isNaN` on purpose: `isNaN`
    // is a test on the *bit pattern*, and needing the bits in the cold block makes LLVM
    // load the operand into a GPR and `fmov` it into the FP register on the fast path --
    // the 11-cycle sequence of Apple Silicon CPU Optimization Guide §5.5.1.
    guard _fastPath(value > lowerBound && value < upperBound) else {
        return value == value ? .integerOverflow : .invalidConversionToInteger
    }
    store(convert(value))
    return nil
}

extension Float32 {
    @inline(__always)
    func truncToI32S(_ store: (UInt32) -> Void) -> ConversionTrap? {
        wasmTruncating(self, lowerBound: -2147483904.0, upperBound: 2147483648.0, saturating: { $0.truncSatToI32S }, into: store)
    }
    @inline(__always)
    func truncToI32U(_ store: (UInt32) -> Void) -> ConversionTrap? {
        wasmTruncating(self, lowerBound: -1.0, upperBound: 4294967296.0, saturating: { $0.truncSatToI32U }, into: store)
    }
    @inline(__always)
    func truncToI64S(_ store: (UInt64) -> Void) -> ConversionTrap? {
        wasmTruncating(self, lowerBound: -9223373136366403584.0, upperBound: 9223372036854775808.0, saturating: { $0.truncSatToI64S }, into: store)
    }
    @inline(__always)
    func truncToI64U(_ store: (UInt64) -> Void) -> ConversionTrap? {
        wasmTruncating(self, lowerBound: -1.0, upperBound: 18446744073709551616.0, saturating: { $0.truncSatToI64U }, into: store)
    }
    var truncSatToI32S: UInt32 { UInt32(bitPattern: _llvmFPToSISatI32F32(self)) }
    var truncSatToI32U: UInt32 { _llvmFPToUISatI32F32(self) }
    var truncSatToI64S: UInt64 { UInt64(bitPattern: _llvmFPToSISatI64F32(self)) }
    var truncSatToI64U: UInt64 { _llvmFPToUISatI64F32(self) }
    var promoteF32: Float64 { Float64(self) }
    var reinterpretToI32: UInt32 { bitPattern }
}

extension Float64 {
    @inline(__always)
    func truncToI32S(_ store: (UInt32) -> Void) -> ConversionTrap? {
        wasmTruncating(self, lowerBound: -2147483649.0, upperBound: 2147483648.0, saturating: { $0.truncSatToI32S }, into: store)
    }
    @inline(__always)
    func truncToI32U(_ store: (UInt32) -> Void) -> ConversionTrap? {
        wasmTruncating(self, lowerBound: -1.0, upperBound: 4294967296.0, saturating: { $0.truncSatToI32U }, into: store)
    }
    @inline(__always)
    func truncToI64S(_ store: (UInt64) -> Void) -> ConversionTrap? {
        wasmTruncating(self, lowerBound: -9223372036854777856.0, upperBound: 9223372036854775808.0, saturating: { $0.truncSatToI64S }, into: store)
    }
    @inline(__always)
    func truncToI64U(_ store: (UInt64) -> Void) -> ConversionTrap? {
        wasmTruncating(self, lowerBound: -1.0, upperBound: 18446744073709551616.0, saturating: { $0.truncSatToI64U }, into: store)
    }
    var truncSatToI32S: UInt32 { UInt32(bitPattern: _llvmFPToSISatI32F64(self)) }
    var truncSatToI32U: UInt32 { _llvmFPToUISatI32F64(self) }
    var truncSatToI64S: UInt64 { UInt64(bitPattern: _llvmFPToSISatI64F64(self)) }
    var truncSatToI64U: UInt64 { _llvmFPToUISatI64F64(self) }
    var demoteF64: Float32 { Float32(self) }
    var reinterpretToI64: UInt64 { bitPattern }
}
