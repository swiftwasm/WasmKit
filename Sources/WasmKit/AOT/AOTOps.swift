/// The operations native code performs through the runtime rather than inline.
///
/// Each numeric operation here forwards to the helper the interpreter uses for the same
/// instruction, so a function computes the same result, and raises the same trap, whichever tier
/// runs it. They are inlinable and inline into the generated code. The trap constructors are the
/// opposite: kept out of line, on the cold path.
@_spi(AOT)
public enum AOTOps {
    // MARK: - Traps

    @inline(never)
    public static func memoryOutOfBounds() -> Trap { Trap(.memoryOutOfBounds) }
    @inline(never)
    public static func unreachable() -> Trap { Trap(.unreachable) }
    @inline(never)
    public static func callStackExhausted() -> Trap { Trap(.callStackExhausted) }
    @inline(never)
    public static func outOfFuel() -> Trap { Trap(.outOfFuel) }

    // MARK: - Link table

    /// The storage of a global, from the value of its slot in a link-table region: the value as a
    /// 64-bit slot holds it (for a `v128`, its low half, followed by the high one).
    @inlinable @inline(__always)
    public static func global(_ slot: UInt64) -> UnsafeMutablePointer<UInt64> {
        UnsafeMutablePointer(bitPattern: UInt(slot)).unsafelyUnwrapped
    }

    /// The link-table region of a function called directly, from the value of its slot in the
    /// caller's region.
    @inlinable @inline(__always)
    public static func region(_ slot: UInt64) -> UnsafePointer<UInt64> {
        UnsafePointer(bitPattern: UInt(slot)).unsafelyUnwrapped
    }

    // MARK: - Values

    /// `1` for `true` and `0` for `false`, as Wasm comparisons produce them.
    @inlinable public static func bool(_ value: Bool) -> UInt32 { value ? 1 : 0 }

    /// Returns `value`, hiding from Swift's diagnostics that it may be a constant.
    ///
    /// Generated code routes every branch condition through this. Wasm code often branches on
    /// constants, and Swift would warn that the branch not taken "will never be executed"; its
    /// diagnostics run before inlining, so they cannot see through this call, while the optimizer
    /// inlines it away afterwards.
    @inlinable public static func opaque<T>(_ value: T) -> T { value }

    // MARK: - Integer division

    @inlinable public static func i32DivS(_ a: UInt32, _ b: UInt32) throws -> UInt32 { try a.divS(b) }
    @inlinable public static func i32DivU(_ a: UInt32, _ b: UInt32) throws -> UInt32 { try a.divU(b) }
    @inlinable public static func i32RemS(_ a: UInt32, _ b: UInt32) throws -> UInt32 { try a.remS(b) }
    @inlinable public static func i32RemU(_ a: UInt32, _ b: UInt32) throws -> UInt32 { try a.remU(b) }
    @inlinable public static func i64DivS(_ a: UInt64, _ b: UInt64) throws -> UInt64 { try a.divS(b) }
    @inlinable public static func i64DivU(_ a: UInt64, _ b: UInt64) throws -> UInt64 { try a.divU(b) }
    @inlinable public static func i64RemS(_ a: UInt64, _ b: UInt64) throws -> UInt64 { try a.remS(b) }
    @inlinable public static func i64RemU(_ a: UInt64, _ b: UInt64) throws -> UInt64 { try a.remU(b) }

    // MARK: - Shifts and rotations

    @inlinable public static func i32Shl(_ a: UInt32, _ b: UInt32) -> UInt32 { a.shl(b) }
    @inlinable public static func i32ShrS(_ a: UInt32, _ b: UInt32) -> UInt32 { a.shrS(b) }
    @inlinable public static func i32ShrU(_ a: UInt32, _ b: UInt32) -> UInt32 { a.shrU(b) }
    @inlinable public static func i32Rotl(_ a: UInt32, _ b: UInt32) -> UInt32 { a.rotl(b) }
    @inlinable public static func i32Rotr(_ a: UInt32, _ b: UInt32) -> UInt32 { a.rotr(b) }
    @inlinable public static func i64Shl(_ a: UInt64, _ b: UInt64) -> UInt64 { a.shl(b) }
    @inlinable public static func i64ShrS(_ a: UInt64, _ b: UInt64) -> UInt64 { a.shrS(b) }
    @inlinable public static func i64ShrU(_ a: UInt64, _ b: UInt64) -> UInt64 { a.shrU(b) }
    @inlinable public static func i64Rotl(_ a: UInt64, _ b: UInt64) -> UInt64 { a.rotl(b) }
    @inlinable public static func i64Rotr(_ a: UInt64, _ b: UInt64) -> UInt64 { a.rotr(b) }

    // MARK: - Floating point

    @inlinable public static func f32Min(_ a: Float32, _ b: Float32) -> Float32 { a.min(b) }
    @inlinable public static func f32Max(_ a: Float32, _ b: Float32) -> Float32 { a.max(b) }
    @inlinable public static func f32CopySign(_ a: Float32, _ b: Float32) -> Float32 { a.copySign(b) }
    @inlinable public static func f32Nearest(_ a: Float32) -> Float32 { a.nearest }
    @inlinable public static func f32Ceil(_ a: Float32) -> Float32 { a.ceil }
    @inlinable public static func f32Floor(_ a: Float32) -> Float32 { a.floor }
    @inlinable public static func f32Trunc(_ a: Float32) -> Float32 { a.trunc }
    @inlinable public static func f32Sqrt(_ a: Float32) -> Float32 { a.sqrt }
    @inlinable public static func f64Min(_ a: Float64, _ b: Float64) -> Float64 { a.min(b) }
    @inlinable public static func f64Max(_ a: Float64, _ b: Float64) -> Float64 { a.max(b) }
    @inlinable public static func f64CopySign(_ a: Float64, _ b: Float64) -> Float64 { a.copySign(b) }
    @inlinable public static func f64Nearest(_ a: Float64) -> Float64 { a.nearest }
    @inlinable public static func f64Ceil(_ a: Float64) -> Float64 { a.ceil }
    @inlinable public static func f64Floor(_ a: Float64) -> Float64 { a.floor }
    @inlinable public static func f64Trunc(_ a: Float64) -> Float64 { a.trunc }
    @inlinable public static func f64Sqrt(_ a: Float64) -> Float64 { a.sqrt }

    // MARK: - Float to integer

    @inlinable public static func i32TruncF32S(_ a: Float32) throws -> UInt32 { try a.truncToI32S }
    @inlinable public static func i32TruncF32U(_ a: Float32) throws -> UInt32 { try a.truncToI32U }
    @inlinable public static func i32TruncF64S(_ a: Float64) throws -> UInt32 { try a.truncToI32S }
    @inlinable public static func i32TruncF64U(_ a: Float64) throws -> UInt32 { try a.truncToI32U }
    @inlinable public static func i64TruncF32S(_ a: Float32) throws -> UInt64 { try a.truncToI64S }
    @inlinable public static func i64TruncF32U(_ a: Float32) throws -> UInt64 { try a.truncToI64U }
    @inlinable public static func i64TruncF64S(_ a: Float64) throws -> UInt64 { try a.truncToI64S }
    @inlinable public static func i64TruncF64U(_ a: Float64) throws -> UInt64 { try a.truncToI64U }
    @inlinable public static func i32TruncSatF32S(_ a: Float32) -> UInt32 { a.truncSatToI32S }
    @inlinable public static func i32TruncSatF32U(_ a: Float32) -> UInt32 { a.truncSatToI32U }
    @inlinable public static func i32TruncSatF64S(_ a: Float64) -> UInt32 { a.truncSatToI32S }
    @inlinable public static func i32TruncSatF64U(_ a: Float64) -> UInt32 { a.truncSatToI32U }
    @inlinable public static func i64TruncSatF32S(_ a: Float32) -> UInt64 { a.truncSatToI64S }
    @inlinable public static func i64TruncSatF32U(_ a: Float32) -> UInt64 { a.truncSatToI64U }
    @inlinable public static func i64TruncSatF64S(_ a: Float64) -> UInt64 { a.truncSatToI64S }
    @inlinable public static func i64TruncSatF64U(_ a: Float64) -> UInt64 { a.truncSatToI64U }

    // MARK: - Integer to float

    @inlinable public static func f32ConvertI32S(_ a: UInt32) -> Float32 { a.convertToF32S }
    @inlinable public static func f32ConvertI32U(_ a: UInt32) -> Float32 { a.convertToF32U }
    @inlinable public static func f32ConvertI64S(_ a: UInt64) -> Float32 { a.convertToF32S }
    @inlinable public static func f32ConvertI64U(_ a: UInt64) -> Float32 { a.convertToF32U }
    @inlinable public static func f64ConvertI32S(_ a: UInt32) -> Float64 { a.convertToF64S }
    @inlinable public static func f64ConvertI32U(_ a: UInt32) -> Float64 { a.convertToF64U }
    @inlinable public static func f64ConvertI64S(_ a: UInt64) -> Float64 { a.convertToF64S }
    @inlinable public static func f64ConvertI64U(_ a: UInt64) -> Float64 { a.convertToF64U }
}
