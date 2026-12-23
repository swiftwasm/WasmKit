import WasmTypes

/// > Note:
/// <https://webassembly.github.io/spec/core/syntax/types.html#value-types>

public typealias ReferenceType = WasmTypes.ReferenceType

/// A value the host chooses for an `externref`.
public typealias ExternAddress = Int
/// The index of a caught exception, as an `exnref` holds it.
typealias ExceptionAddress = Int

@available(*, unavailable, message: "Address-based APIs has been removed; use `Function` instead")
public typealias FunctionAddress = Int
@available(*, unavailable, message: "Address-based APIs has been removed; use `Table` instead")
public typealias TableAddress = Int
@available(*, unavailable, message: "Address-based APIs has been removed; use `Memory` instead")
public typealias MemoryAddress = Int
@available(*, unavailable, message: "Address-based APIs has been removed; use `Global` instead")
public typealias GlobalAddress = Int
@available(*, unavailable, message: "Address-based APIs has been removed")
public typealias ElementAddress = Int
@available(*, unavailable, message: "Address-based APIs has been removed")
public typealias DataAddress = Int

/// The engine's own representation of a value, in which a reference is the
/// bits it has in a value slot. It is only meaningful within the store that
/// made it, so it never crosses the public API: ``Value`` does.
enum RawValue: Hashable {
    case i32(UInt32)
    case i64(UInt64)
    case f32(UInt32)
    case f64(UInt64)
    case v128(V128)
    case ref(RawReference)
}

/// The engine's own representation of a reference: a function reference is
/// the address of the function's entity. See ``RawValue``.
enum RawReference: Hashable {
    case function(Int?)
    case extern(ExternAddress?)
    case exception(ExceptionAddress?)
}

extension RawValue {
    var i32: UInt32 {
        guard case .i32(let result) = self else { fatalError() }
        return result
    }

    var i64: UInt64 {
        guard case .i64(let result) = self else { fatalError() }
        return result
    }

    static func descriptionList(_ values: [RawValue]) -> String {
        values.map { $0.description }.joined(separator: ", ")
    }
}

extension RawValue: CustomStringConvertible {
    var description: String {
        switch self {
        case .i32(let value): return "i32(\(value))"
        case .i64(let value): return "i64(\(value))"
        case .f32(let bitPattern): return "f32(0x\(String(bitPattern, radix: 16)))"
        case .f64(let bitPattern): return "f64(0x\(String(bitPattern, radix: 16)))"
        case .v128(let value): return "v128(\(value))"
        case .ref(let reference): return reference.description
        }
    }
}

extension RawReference: CustomStringConvertible {
    var description: String {
        func describe(_ address: Int?) -> String { address.map { "\($0)" } ?? "null" }
        switch self {
        case .function(let address): return "funcref(\(describe(address)))"
        case .extern(let address): return "externref(\(describe(address)))"
        case .exception(let address): return "exnref(\(describe(address)))"
        }
    }
}

/// A WebAssembly value, as the host passes it to and receives it from a guest.
public enum Value: Equatable {
    /// Value of a 32-bit signed or unsigned integer.
    case i32(UInt32)
    /// Value of a 64-bit signed or unsigned integer.
    case i64(UInt64)
    /// Value of a 32-bit IEEE 754 floating-point number.
    case f32(UInt32)
    /// Value of a 64-bit IEEE 754 floating-point number.
    case f64(UInt64)
    /// 128-bit vector of packed integer or floating-point data.
    case v128(V128)
    /// Reference value.
    case ref(Reference)
}

/// A WebAssembly reference.
///
/// A function or exception reference belongs to the store of the entity it
/// refers to, and keeps that store alive. Giving it to a table, a global or a
/// function of another store is a programming error, and stops execution.
public enum Reference: Equatable {
    /// A reference to a function, or a null `funcref`.
    case function(Function?)
    /// A reference to a host value, or a null `externref`. The host chooses
    /// the value, and WebAssembly code cannot look into it.
    case extern(ExternAddress?)
    /// A reference to a caught exception, or a null `exnref`.
    case exception(Exception?)
}

/// An exception that WebAssembly code caught, as an `exnref` refers to it.
///
/// Only the engine makes one: the host receives it in an `exnref` value, and
/// can pass it back to the same store.
public struct Exception: Equatable {
    let address: ExceptionAddress
    let store: Store

    init(address: ExceptionAddress, store: Store) {
        self.address = address
        self.store = store
    }
}

extension Value {
    /// Create a new value from a signed 32-bit integer.
    public init(signed value: Int32) {
        self = .i32(UInt32(bitPattern: value))
    }

    /// Create a new value from a signed 64-bit integer.
    public init(signed value: Int64) {
        self = .i64(UInt64(bitPattern: value))
    }

    /// Create a new value from a 32-bit floating-point number.
    public static func fromFloat32(_ value: Float32) -> Value {
        return .f32(value.bitPattern)
    }

    /// Create a new value from a 64-bit floating-point number.
    public static func fromFloat64(_ value: Float64) -> Value {
        return .f64(value.bitPattern)
    }

    /// Returns the value as a 32-bit signed integer.
    /// - Precondition: The value is of type `i32`.
    public var i32: UInt32 {
        guard case .i32(let result) = self else { fatalError() }
        return result
    }

    /// Returns the value as a 64-bit signed integer.
    /// - Precondition: The value is of type `i64`.
    public var i64: UInt64 {
        guard case .i64(let result) = self else { fatalError() }
        return result
    }

    /// Returns the value as a 32-bit floating-point number.
    /// - Precondition: The value is of type `f32`.
    public var f32: UInt32 {
        guard case .f32(let result) = self else { fatalError() }
        return result
    }

    /// Returns the value as a 64-bit floating-point number.
    /// - Precondition: The value is of type `f64`.
    public var f64: UInt64 {
        guard case .f64(let result) = self else { fatalError() }
        return result
    }

    /// Returns the descriptions of `values` joined with ", ".
    public static func descriptionList(_ values: [Value]) -> String {
        values.map { $0.description }.joined(separator: ", ")
    }
}

extension Value: CustomStringConvertible {
    public var description: String {
        switch self {
        case .i32, .i64, .f32, .f64, .v128:
            // A number has no store, so any store would do; avoid needing one.
            return RawValue(number: self).description
        case .ref(let reference): return reference.description
        }
    }
}

extension Reference: CustomStringConvertible {
    public var description: String {
        switch self {
        case .function(nil): return "funcref(null)"
        case .function(let function?): return "funcref(\(function.handle.bitPattern))"
        case .extern(nil): return "externref(null)"
        case .extern(let value?): return "externref(\(value))"
        case .exception(nil): return "exnref(null)"
        case .exception(let exception?): return "exnref(\(exception.address))"
        }
    }
}

extension RawValue {
    /// The raw form of a number value.
    fileprivate init(number value: Value) {
        switch value {
        case .i32(let value): self = .i32(value)
        case .i64(let value): self = .i64(value)
        case .f32(let value): self = .f32(value)
        case .f64(let value): self = .f64(value)
        case .v128(let value): self = .v128(value)
        case .ref: preconditionFailure("not a number")
        }
    }
}

extension Value {
    /// The public form of a value of `store`.
    init(_ raw: RawValue, store: Store) {
        switch raw {
        case .i32(let value): self = .i32(value)
        case .i64(let value): self = .i64(value)
        case .f32(let value): self = .f32(value)
        case .f64(let value): self = .f64(value)
        case .v128(let value): self = .v128(value)
        case .ref(let reference): self = .ref(Reference(reference, store: store))
        }
    }

    /// The raw form of this value, for use in `store`.
    ///
    /// - Precondition: A reference in the value belongs to `store`.
    func raw(in store: Store) -> RawValue {
        switch self {
        case .i32(let value): return .i32(value)
        case .i64(let value): return .i64(value)
        case .f32(let value): return .f32(value)
        case .f64(let value): return .f64(value)
        case .v128(let value): return .v128(value)
        case .ref(let reference): return .ref(reference.raw(in: store))
        }
    }
}

extension Array where Element == Value {
    /// The raw forms of these values, for use in `store`.
    func raw(in store: Store) -> [RawValue] {
        map { $0.raw(in: store) }
    }
}

extension Array where Element == RawValue {
    /// The public forms of these values of `store`.
    func publicValues(in store: Store) -> [Value] {
        map { Value($0, store: store) }
    }
}

extension Reference {
    /// The public form of a reference of `store`.
    init(_ raw: RawReference, store: Store) {
        switch raw {
        case .function(nil): self = .function(nil)
        case .function(let address?):
            self = .function(Function(handle: InternalFunction(bitPattern: address), store: store))
        case .extern(let value): self = .extern(value)
        case .exception(nil): self = .exception(nil)
        case .exception(let address?): self = .exception(Exception(address: address, store: store))
        }
    }

    /// The raw form of this reference, for use in `store`.
    ///
    /// - Precondition: The reference belongs to `store`.
    func raw(in store: Store) -> RawReference {
        switch self {
        case .function(nil): return .function(nil)
        case .function(let function?):
            precondition(function.store === store, "a function reference was used in a store other than its own")
            return .function(function.handle.bitPattern)
        case .extern(let value): return .extern(value)
        case .exception(nil): return .exception(nil)
        case .exception(let exception?):
            precondition(exception.store === store, "an exception reference was used in a store other than its own")
            return .exception(exception.address)
        }
    }
}

extension RawValue {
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
    func rotl(_ other: Self) -> Self {
        let shift = other % Self(Self.bitWidth)
        return self << shift | self >> (Self(Self.bitWidth) - shift)
    }
    func rotr(_ other: Self) -> Self {
        let shift = other % Self(Self.bitWidth)
        return self >> shift | self << (Self(Self.bitWidth) - shift)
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

extension FloatingPoint {
    func min(_ other: Self) -> Self {
        guard !isNaN && !other.isNaN else {
            return .nan
        }
        // min(0.0, -0.0) returns 0.0 in Swift, but wasm expects to return -0.0
        // spec: https://webassembly.github.io/spec/core/exec/numerics.html#op-fmin
        if self.isZero, self == other {
            return self.sign == .minus ? self : other
        }
        return Swift.min(self, other)
    }
    func max(_ other: Self) -> Self {
        guard !isNaN && !other.isNaN else {
            return .nan
        }
        //  max(-0.0, 0.0) returns -0.0 in Swift, but wasm expects to return 0.0
        // spec: https://webassembly.github.io/spec/core/exec/numerics.html#op-fmax
        if self.isZero, self == other {
            return self.sign == .plus ? self : other
        }
        return Swift.max(self, other)
    }
}

extension BinaryFloatingPoint {
    /// The saturating truncation `trunc_sat` performs: NaN becomes zero and a
    /// value outside the destination range clamps to its nearest end.
    @inline(__always)
    fileprivate func truncSat<T: FixedWidthInteger>(rounding: (Self) -> T, max: Self, min: Self) -> T {
        guard !self.isNaN else { return .zero }
        if self <= min { return .min }
        if self >= max { return .max }
        return rounding(self)
    }
}

// `f32` operations on a whole slot, the value and a `+0.0` high half, for the
// `f32x2` accessor. Each maps `+0.0` to `+0.0`, so the high half stays zero, and the
// slot is loaded, computed and stored without moving the result out of FP registers.
extension SIMD2 where Scalar == Float32 {
    func add(_ other: Self) -> Self { self + other }
    func sub(_ other: Self) -> Self { self - other }
    func mul(_ other: Self) -> Self { self * other }
    var sqrt: Self { self.squareRoot() }
    var ceil: Self { self.rounded(.up) }
    var floor: Self { self.rounded(.down) }
    var trunc: Self { self.rounded(.towardZero) }
    var nearest: Self { self.rounded(.toNearestOrEven) }
}

extension SIMD2 where Scalar == UInt32 {
    var convertToF32S: SIMD2<Float32> { SIMD2<Float32>(SIMD2<Int32>(truncatingIfNeeded: self)) }
    var convertToF32U: SIMD2<Float32> { SIMD2<Float32>(self) }
}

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

extension FloatingPoint {
    @inline(__always)
    fileprivate func truncTo<T: FixedWidthInteger>(
        rounding: (Self) -> T,
        max: Self, min: Self
    ) throws -> T {
        guard !self.isNaN else { throw Trap(.invalidConversionToInteger) }
        if self <= min || self >= max {
            throw Trap(.integerOverflow)
        }
        return rounding(self)
    }
}

extension Float32 {
    var truncToI32S: UInt32 {
        get throws {
            return try truncTo(rounding: { Int32($0) }, max: 2147483648.0, min: -2147483904.0).unsigned
        }
    }
    var truncToI64S: UInt64 {
        get throws {
            return try truncTo(rounding: { Int64($0) }, max: 9223372036854775808.0, min: -9223373136366403584.0).unsigned
        }
    }
    var truncToI32U: UInt32 {
        get throws {
            return try truncTo(rounding: { UInt32($0) }, max: 4294967296.0, min: -1.0)
        }
    }
    var truncToI64U: UInt64 {
        get throws {
            return try truncTo(rounding: { UInt64($0) }, max: 18446744073709551616.0, min: -1.0)
        }
    }
    var truncSatToI32S: UInt32 { UInt32(bitPattern: truncSat(rounding: { Int32($0) }, max: 2147483648.0, min: -2147483904.0)) }
    var truncSatToI64S: UInt64 { UInt64(bitPattern: truncSat(rounding: { Int64($0) }, max: 9223372036854775808.0, min: -9223373136366403584.0)) }
    var truncSatToI32U: UInt32 { truncSat(rounding: { UInt32($0) }, max: 4294967296.0, min: -1.0) }
    var truncSatToI64U: UInt64 { truncSat(rounding: { UInt64($0) }, max: 18446744073709551616.0, min: -1.0) }
    var promoteF32: Float64 { Float64(self) }
    var reinterpretToI32: UInt32 { bitPattern }
}
extension Float64 {
    var truncToI32S: UInt32 {
        get throws {
            return try truncTo(rounding: { Int32($0) }, max: 2147483648.0, min: -2147483649.0).unsigned
        }
    }
    var truncToI64S: UInt64 {
        get throws {
            return try truncTo(rounding: { Int64($0) }, max: 9223372036854775808.0, min: -9223372036854777856.0).unsigned
        }
    }
    var truncToI32U: UInt32 {
        get throws {
            return try truncTo(rounding: { UInt32($0) }, max: 4294967296.0, min: -1.0)
        }
    }
    var truncToI64U: UInt64 {
        get throws {
            return try truncTo(rounding: { UInt64($0) }, max: 18446744073709551616.0, min: -1.0)
        }
    }
    var truncSatToI32S: UInt32 { UInt32(bitPattern: truncSat(rounding: { Int32($0) }, max: 2147483648.0, min: -2147483649.0)) }
    var truncSatToI64S: UInt64 { UInt64(bitPattern: truncSat(rounding: { Int64($0) }, max: 9223372036854775808.0, min: -9223372036854777856.0)) }
    var truncSatToI32U: UInt32 { truncSat(rounding: { UInt32($0) }, max: 4294967296.0, min: -1.0) }
    var truncSatToI64U: UInt64 { truncSat(rounding: { UInt64($0) }, max: 18446744073709551616.0, min: -1.0) }
    var demoteF64: Float32 { Float32(self) }
    var reinterpretToI64: UInt64 { bitPattern }
}
