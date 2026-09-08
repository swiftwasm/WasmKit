/// Support for the immediate-operand integer instructions (`i32AddImm`,
/// `i64AndImm`, `i32LtUImm`, `brIfI32NeImm`, ...).
///
/// The immediate is a single `Int32` field in the instruction, which is the
/// widest constant that still lets the whole immediate fit one 8-byte code slot
/// next to two pre-shifted `VReg`s. `i32` operands take its raw bit pattern, so
/// every `i32` constant is representable; `i64` operands take it
/// **sign-extended**, and the translator falls back to the register-register
/// form (reading the constant pool) when a constant does not survive that
/// round trip.

extension Instruction.BinaryImmOperand {
    /// The immediate as an `i32` operand: the raw 32-bit pattern.
    @inline(__always)
    var i32: UInt32 { UInt32(bitPattern: imm) }

    /// The immediate as an `i64` operand: sign-extended to 64 bits.
    @inline(__always)
    var i64: UInt64 { UInt64(bitPattern: Int64(imm)) }
}

extension Instruction.AccBinaryImmOperand {
    /// The immediate as an `i32` operand: the raw 32-bit pattern.
    @inline(__always)
    var i32: UInt32 { UInt32(bitPattern: imm) }

    /// The immediate as an `i64` operand: sign-extended to 64 bits.
    @inline(__always)
    var i64: UInt64 { UInt64(bitPattern: Int64(imm)) }
}

extension Instruction.BrIfCmpImmOperand {
    /// The immediate as an `i32` operand: the raw 32-bit pattern.
    @inline(__always)
    var i32: UInt32 { UInt32(bitPattern: imm) }

    /// The immediate as an `i64` operand: sign-extended to 64 bits.
    @inline(__always)
    var i64: UInt64 { UInt64(bitPattern: Int64(imm)) }
}

extension Instruction.SelectCmpImmOperand {
    /// The immediate as an `i32` operand: the raw 32-bit pattern.
    @inline(__always)
    var i32: UInt32 { UInt32(bitPattern: imm) }

    /// The immediate as an `i64` operand: sign-extended to 64 bits.
    @inline(__always)
    var i64: UInt64 { UInt64(bitPattern: Int64(imm)) }
}

extension Instruction.BrIfAccCmpImmOperand {
    /// The immediate as an `i32` operand: the raw 32-bit pattern.
    @inline(__always)
    var i32: UInt32 { UInt32(bitPattern: imm) }

    /// The immediate as an `i64` operand: sign-extended to 64 bits.
    @inline(__always)
    var i64: UInt64 { UInt64(bitPattern: Int64(imm)) }
}
