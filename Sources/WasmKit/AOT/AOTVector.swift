// A `v128` value in ahead-of-time compiled code.
//
// The generated code works on lanes through Swift's SIMD types, which the Swift compiler keeps in
// vector registers, so a lane-wise Wasm operation compiles to the machine's vector instruction
// rather than to the lane-at-a-time loop the interpreter runs (see `SIMDNumeric.swift`).
//
// The operations here are the ones whose Wasm rules are not an ordinary Swift SIMD expression:
// saturating arithmetic, `min` and `max` with their NaN and signed-zero behaviour, the rounding
// operations, the narrowing and widening conversions, and the reductions. Everything else the
// generator emits inline.

/// The 128 bits of a `v128` value, as lanes and as the pair of 64-bit words a frame slot, a
/// global and `V128Storage` hold.
///
/// The storage is a SIMD type so that the compiler keeps the value in one vector register; a
/// struct of two words made it split the value into a pair of scalars and put it back together
/// around every operation.
@_spi(AOT)
public struct AOTVector: Equatable, Sendable {
    public var bytes: SIMD16<UInt8>

    @inlinable @inline(__always)
    public init(lo: UInt64, hi: UInt64) {
        self.bytes = unsafeBitCast(SIMD2<UInt64>(lo, hi), to: SIMD16<UInt8>.self)
    }

    /// The low 64 bits, which is the word the lower of a value's two slots holds.
    public var lo: UInt64 { @inlinable @inline(__always) get { i64x2[0] } }
    /// The high 64 bits.
    public var hi: UInt64 { @inlinable @inline(__always) get { i64x2[1] } }

    /// The all-zero vector, which is what a `v128` local starts as.
    @inlinable @inline(__always)
    public static var zero: AOTVector { AOTVector(lanes: SIMD16<UInt8>()) }

    // MARK: - Lanes
    //
    // `unsafeBitCast` here is a reinterpretation of a value, not of memory, so the 16-byte
    // alignment a SIMD type asks for is not a consideration; all of these are 16 bytes wide.

    @inlinable @inline(__always)
    public init<V: SIMD>(lanes: V) where V.Scalar: FixedWidthInteger {
        self.bytes = unsafeBitCast(lanes, to: SIMD16<UInt8>.self)
    }

    @inlinable @inline(__always)
    public init(f32x4 lanes: SIMD4<Float>) { self.bytes = unsafeBitCast(lanes, to: SIMD16<UInt8>.self) }

    @inlinable @inline(__always)
    public init(f64x2 lanes: SIMD2<Double>) { self.bytes = unsafeBitCast(lanes, to: SIMD16<UInt8>.self) }

    /// The lanes of this vector as `V`, which must be 16 bytes wide.
    @inlinable @inline(__always)
    public func lanes<V: SIMD>(as type: V.Type) -> V { unsafeBitCast(bytes, to: V.self) }

    public var i8x16: SIMD16<UInt8> { @inlinable @inline(__always) get { lanes(as: SIMD16<UInt8>.self) } }
    public var i8x16s: SIMD16<Int8> { @inlinable @inline(__always) get { lanes(as: SIMD16<Int8>.self) } }
    public var i16x8: SIMD8<UInt16> { @inlinable @inline(__always) get { lanes(as: SIMD8<UInt16>.self) } }
    public var i16x8s: SIMD8<Int16> { @inlinable @inline(__always) get { lanes(as: SIMD8<Int16>.self) } }
    public var i32x4: SIMD4<UInt32> { @inlinable @inline(__always) get { lanes(as: SIMD4<UInt32>.self) } }
    public var i32x4s: SIMD4<Int32> { @inlinable @inline(__always) get { lanes(as: SIMD4<Int32>.self) } }
    public var i64x2: SIMD2<UInt64> { @inlinable @inline(__always) get { lanes(as: SIMD2<UInt64>.self) } }
    public var i64x2s: SIMD2<Int64> { @inlinable @inline(__always) get { lanes(as: SIMD2<Int64>.self) } }
    public var f32x4: SIMD4<Float> { @inlinable @inline(__always) get { unsafeBitCast(bytes, to: SIMD4<Float>.self) } }
    public var f64x2: SIMD2<Double> { @inlinable @inline(__always) get { unsafeBitCast(bytes, to: SIMD2<Double>.self) } }

    // MARK: - Reductions

    /// `v128.any_true`: whether any bit is set.
    @inlinable @inline(__always)
    public var anyTrue: UInt32 { any(i64x2 .!= SIMD2<UInt64>()) ? 1 : 0 }

    /// `i8x16.all_true` and friends: whether every lane of `lanes` is nonzero.
    @inlinable @inline(__always)
    public static func allTrue<V: SIMD>(_ lanes: V) -> UInt32 where V.Scalar: FixedWidthInteger {
        all(lanes .!= V()) ? 1 : 0
    }

    /// `i8x16.bitmask` and friends: the sign bit of each lane, lane 0 in the low bit.
    @inlinable @inline(__always)
    public static func bitmask<V: SIMD>(_ lanes: V) -> UInt32 where V.Scalar: FixedWidthInteger & SignedInteger {
        var mask: UInt32 = 0
        for index in 0..<V.scalarCount where lanes[index] < 0 {
            mask |= 1 << UInt32(index)
        }
        return mask
    }

    // MARK: - Lanes as a comparison produces them

    /// All ones in the lanes `mask` selects and zero in the rest, as a Wasm lane-wise comparison
    /// produces them.
    @inlinable @inline(__always)
    public static func mask16(_ mask: SIMDMask<SIMD16<Int8>>) -> AOTVector {
        AOTVector(lanes: SIMD16<UInt8>.zero.replacing(with: SIMD16<UInt8>(repeating: .max), where: mask))
    }

    @inlinable @inline(__always)
    public static func mask8(_ mask: SIMDMask<SIMD8<Int16>>) -> AOTVector {
        AOTVector(lanes: SIMD8<UInt16>.zero.replacing(with: SIMD8<UInt16>(repeating: .max), where: mask))
    }

    @inlinable @inline(__always)
    public static func mask4(_ mask: SIMDMask<SIMD4<Int32>>) -> AOTVector {
        AOTVector(lanes: SIMD4<UInt32>.zero.replacing(with: SIMD4<UInt32>(repeating: .max), where: mask))
    }

    @inlinable @inline(__always)
    public static func mask2(_ mask: SIMDMask<SIMD2<Int64>>) -> AOTVector {
        AOTVector(lanes: SIMD2<UInt64>.zero.replacing(with: SIMD2<UInt64>(repeating: .max), where: mask))
    }

    // MARK: - Replacing one lane

    /// `i8x16.replace_lane` and its integer siblings.
    @inlinable @inline(__always)
    public static func replacingLane<V: SIMD>(_ lanes: V, _ index: Int, _ value: V.Scalar) -> AOTVector
    where V.Scalar: FixedWidthInteger {
        var lanes = lanes
        lanes[index] = value
        return AOTVector(lanes: lanes)
    }

    /// `f32x4.replace_lane`.
    @inlinable @inline(__always)
    public static func replacingLane(_ lanes: SIMD4<Float>, _ index: Int, _ value: Float) -> AOTVector {
        var lanes = lanes
        lanes[index] = value
        return AOTVector(f32x4: lanes)
    }

    /// `f64x2.replace_lane`.
    @inlinable @inline(__always)
    public static func replacingLane(_ lanes: SIMD2<Double>, _ index: Int, _ value: Double) -> AOTVector {
        var lanes = lanes
        lanes[index] = value
        return AOTVector(f64x2: lanes)
    }

    /// The lanes of the low half of a vector, for the loads that widen eight bytes.
    @inlinable @inline(__always)
    public static func half<V: SIMD>(_ word: UInt64, as type: V.Type) -> V where V.Scalar: FixedWidthInteger {
        unsafeBitCast(word, to: V.self)
    }

    /// `i8x16.abs` and its siblings: the absolute value, wrapping where the lane is the least
    /// representable value, as Wasm defines it.
    @inlinable @inline(__always)
    public static func abs<V: SIMD>(_ a: V) -> V where V.Scalar: FixedWidthInteger & SignedInteger {
        a.replacing(with: V() &- a, where: a .< V())
    }

    // MARK: - Saturating arithmetic

    /// `i8x16.add_sat_u` and `i16x8.add_sat_u`.
    @inlinable @inline(__always)
    public static func addSat<V: SIMD>(_ a: V, _ b: V) -> V where V.Scalar: FixedWidthInteger & UnsignedInteger {
        let sum = a &+ b
        // Unsigned addition overflowed exactly when the sum came out below either operand.
        return sum.replacing(with: V(repeating: .max), where: sum .< a)
    }

    /// `i8x16.sub_sat_u` and `i16x8.sub_sat_u`.
    @inlinable @inline(__always)
    public static func subSat<V: SIMD>(_ a: V, _ b: V) -> V where V.Scalar: FixedWidthInteger & UnsignedInteger {
        (a &- b).replacing(with: V(), where: a .< b)
    }

    /// `i8x16.add_sat_s` and `i16x8.add_sat_s`.
    @inlinable @inline(__always)
    public static func addSat<V: SIMD>(_ a: V, _ b: V) -> V where V.Scalar: FixedWidthInteger & SignedInteger {
        let sum = a &+ b
        // Signed addition overflowed when both operands differ in sign from the sum.
        return sum.replacing(with: saturation(of: a), where: ((a ^ sum) & (b ^ sum)) .< V())
    }

    /// `i8x16.sub_sat_s` and `i16x8.sub_sat_s`.
    @inlinable @inline(__always)
    public static func subSat<V: SIMD>(_ a: V, _ b: V) -> V where V.Scalar: FixedWidthInteger & SignedInteger {
        let difference = a &- b
        return difference.replacing(with: saturation(of: a), where: ((a ^ b) & (a ^ difference)) .< V())
    }

    /// The bound a lane saturates to when an operation on `a` overflows: the largest value where
    /// `a` is positive, the smallest where it is negative.
    @inlinable @inline(__always)
    static func saturation<V: SIMD>(of a: V) -> V where V.Scalar: FixedWidthInteger & SignedInteger {
        V(repeating: .max).replacing(with: V(repeating: .min), where: a .< V())
    }

    /// `i8x16.avgr_u` and `i16x8.avgr_u`: the average rounded up.
    ///
    /// `(a | b) - ((a ^ b) >> 1)` is the definition's `(a + b + 1) >> 1` without the widening,
    /// and is what the compiler makes the best of: writing the widening out instead, in the shape
    /// the machine's rounding-average instruction is usually recognised from, was three times
    /// slower here and still did not produce that instruction.
    @inlinable @inline(__always)
    public static func avgr<V: SIMD>(_ a: V, _ b: V) -> V where V.Scalar: FixedWidthInteger & UnsignedInteger {
        (a | b) &- ((a ^ b) &>> V(repeating: 1))
    }

    /// `i8x16.popcnt`.
    @inlinable @inline(__always)
    public static func popcnt(_ a: SIMD16<UInt8>) -> AOTVector {
        var lanes = SIMD16<UInt8>()
        for index in 0..<16 {
            lanes[index] = UInt8(a[index].nonzeroBitCount)
        }
        return AOTVector(lanes: lanes)
    }

    /// `i8x16.swizzle`: lane `i` of the result is lane `index[i]` of `a`, or zero where that is
    /// out of range.
    @inlinable @inline(__always)
    public static func swizzle(_ a: SIMD16<UInt8>, _ indices: SIMD16<UInt8>) -> AOTVector {
        var lanes = SIMD16<UInt8>()
        for lane in 0..<16 {
            let index = indices[lane]
            lanes[lane] = index < 16 ? a[Int(index)] : 0
        }
        return AOTVector(lanes: lanes)
    }

    // MARK: - Floating point

    /// `f32x4.min`, which propagates NaN and prefers the negative zero, as the scalar `f32.min`
    /// does; `pointwiseMin` does neither.
    @inlinable @inline(__always)
    public static func min(_ a: SIMD4<Float>, _ b: SIMD4<Float>) -> AOTVector {
        var lanes = SIMD4<Float>()
        for index in 0..<4 { lanes[index] = AOTOps.f32Min(a[index], b[index]) }
        return AOTVector(f32x4: lanes)
    }

    /// `f32x4.max`; see ``min(_:_:)-(SIMD4<Float>,_)``.
    @inlinable @inline(__always)
    public static func max(_ a: SIMD4<Float>, _ b: SIMD4<Float>) -> AOTVector {
        var lanes = SIMD4<Float>()
        for index in 0..<4 { lanes[index] = AOTOps.f32Max(a[index], b[index]) }
        return AOTVector(f32x4: lanes)
    }

    /// `f64x2.min`; see ``min(_:_:)-(SIMD4<Float>,_)``.
    @inlinable @inline(__always)
    public static func min(_ a: SIMD2<Double>, _ b: SIMD2<Double>) -> AOTVector {
        AOTVector(f64x2: SIMD2<Double>(AOTOps.f64Min(a[0], b[0]), AOTOps.f64Min(a[1], b[1])))
    }

    /// `f64x2.max`; see ``min(_:_:)-(SIMD4<Float>,_)``.
    @inlinable @inline(__always)
    public static func max(_ a: SIMD2<Double>, _ b: SIMD2<Double>) -> AOTVector {
        AOTVector(f64x2: SIMD2<Double>(AOTOps.f64Max(a[0], b[0]), AOTOps.f64Max(a[1], b[1])))
    }

    // MARK: - Float to integer

    /// `i32x4.trunc_sat_f32x4_s`, lane-wise through the helper the interpreter uses.
    @inlinable @inline(__always)
    public static func truncSatS(_ a: SIMD4<Float>) -> AOTVector {
        var lanes = SIMD4<UInt32>()
        for index in 0..<4 { lanes[index] = AOTOps.i32TruncSatF32S(a[index]) }
        return AOTVector(lanes: lanes)
    }

    /// `i32x4.trunc_sat_f32x4_u`.
    @inlinable @inline(__always)
    public static func truncSatU(_ a: SIMD4<Float>) -> AOTVector {
        var lanes = SIMD4<UInt32>()
        for index in 0..<4 { lanes[index] = AOTOps.i32TruncSatF32U(a[index]) }
        return AOTVector(lanes: lanes)
    }

    /// `i32x4.trunc_sat_f64x2_s_zero`, whose upper two lanes are zero.
    @inlinable @inline(__always)
    public static func truncSatSZero(_ a: SIMD2<Double>) -> AOTVector {
        AOTVector(
            lanes: SIMD4<UInt32>(
                AOTOps.i32TruncSatF64S(a[0]), AOTOps.i32TruncSatF64S(a[1]), 0, 0))
    }

    /// `i32x4.trunc_sat_f64x2_u_zero`.
    @inlinable @inline(__always)
    public static func truncSatUZero(_ a: SIMD2<Double>) -> AOTVector {
        AOTVector(
            lanes: SIMD4<UInt32>(
                AOTOps.i32TruncSatF64U(a[0]), AOTOps.i32TruncSatF64U(a[1]), 0, 0))
    }

    // MARK: - Bitwise

    /// `v128.bitselect`: bit `i` of `mask` chooses between bit `i` of `a` and of `b`.
    @inlinable @inline(__always)
    public static func bitselect(_ a: AOTVector, _ b: AOTVector, _ mask: AOTVector) -> AOTVector {
        AOTVector(lanes: (a.i64x2 & mask.i64x2) | (b.i64x2 & ~mask.i64x2))
    }
}
