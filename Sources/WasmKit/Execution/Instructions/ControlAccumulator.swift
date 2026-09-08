// Fused compare + branch whose left operand is the accumulator (issue 012).
//
// These are the `brIf{I32,I64}{Eq,Ne,...}` family with the left operand handed
// over in `ireg` instead of loaded from a frame slot: the instruction that
// produced it wrote the register rather than the slot, so the pair costs one
// store and one load fewer and the branch's own handler is two instructions
// shorter. The translator emits them only when the comparison's operand really
// is the value the immediately preceding instruction produced, which is the
// same rewind rule the superinstructions of issue 022 use.
//
// The accumulator is read at the *slot* width: an `i32` comparison names the
// low half (`UInt32(truncatingIfNeeded:)`, i.e. `w4`), a 64-bit one the whole
// register. Signed comparisons go through `.signed`, exactly as the plain
// handlers do.
extension Execution {
    /// Fused `i32.eq` + `br_if` reading the accumulator as its left operand.
    @inline(__always)
    mutating func brIfI32EqAcc(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(UInt32(truncatingIfNeeded: ireg) == sp[i32: immediate.rhs]) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i32.ne` + `br_if` reading the accumulator as its left operand.
    @inline(__always)
    mutating func brIfI32NeAcc(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(UInt32(truncatingIfNeeded: ireg) != sp[i32: immediate.rhs]) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i32.ltS` + `br_if` reading the accumulator as its left operand.
    @inline(__always)
    mutating func brIfI32LtSAcc(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath((UInt32(truncatingIfNeeded: ireg)).signed < (sp[i32: immediate.rhs]).signed) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i32.ltU` + `br_if` reading the accumulator as its left operand.
    @inline(__always)
    mutating func brIfI32LtUAcc(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(UInt32(truncatingIfNeeded: ireg) < sp[i32: immediate.rhs]) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i32.gtS` + `br_if` reading the accumulator as its left operand.
    @inline(__always)
    mutating func brIfI32GtSAcc(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath((UInt32(truncatingIfNeeded: ireg)).signed > (sp[i32: immediate.rhs]).signed) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i32.gtU` + `br_if` reading the accumulator as its left operand.
    @inline(__always)
    mutating func brIfI32GtUAcc(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(UInt32(truncatingIfNeeded: ireg) > sp[i32: immediate.rhs]) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i32.leS` + `br_if` reading the accumulator as its left operand.
    @inline(__always)
    mutating func brIfI32LeSAcc(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath((UInt32(truncatingIfNeeded: ireg)).signed <= (sp[i32: immediate.rhs]).signed) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i32.leU` + `br_if` reading the accumulator as its left operand.
    @inline(__always)
    mutating func brIfI32LeUAcc(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(UInt32(truncatingIfNeeded: ireg) <= sp[i32: immediate.rhs]) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i32.geS` + `br_if` reading the accumulator as its left operand.
    @inline(__always)
    mutating func brIfI32GeSAcc(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath((UInt32(truncatingIfNeeded: ireg)).signed >= (sp[i32: immediate.rhs]).signed) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i32.geU` + `br_if` reading the accumulator as its left operand.
    @inline(__always)
    mutating func brIfI32GeUAcc(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(UInt32(truncatingIfNeeded: ireg) >= sp[i32: immediate.rhs]) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i64.eq` + `br_if` reading the accumulator as its left operand.
    @inline(__always)
    mutating func brIfI64EqAcc(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(ireg == sp[i64: immediate.rhs]) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i64.ne` + `br_if` reading the accumulator as its left operand.
    @inline(__always)
    mutating func brIfI64NeAcc(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(ireg != sp[i64: immediate.rhs]) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i64.ltS` + `br_if` reading the accumulator as its left operand.
    @inline(__always)
    mutating func brIfI64LtSAcc(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath((ireg).signed < (sp[i64: immediate.rhs]).signed) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i64.ltU` + `br_if` reading the accumulator as its left operand.
    @inline(__always)
    mutating func brIfI64LtUAcc(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(ireg < sp[i64: immediate.rhs]) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i64.gtS` + `br_if` reading the accumulator as its left operand.
    @inline(__always)
    mutating func brIfI64GtSAcc(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath((ireg).signed > (sp[i64: immediate.rhs]).signed) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i64.gtU` + `br_if` reading the accumulator as its left operand.
    @inline(__always)
    mutating func brIfI64GtUAcc(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(ireg > sp[i64: immediate.rhs]) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i64.leS` + `br_if` reading the accumulator as its left operand.
    @inline(__always)
    mutating func brIfI64LeSAcc(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath((ireg).signed <= (sp[i64: immediate.rhs]).signed) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i64.leU` + `br_if` reading the accumulator as its left operand.
    @inline(__always)
    mutating func brIfI64LeUAcc(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(ireg <= sp[i64: immediate.rhs]) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i64.geS` + `br_if` reading the accumulator as its left operand.
    @inline(__always)
    mutating func brIfI64GeSAcc(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath((ireg).signed >= (sp[i64: immediate.rhs]).signed) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i64.geU` + `br_if` reading the accumulator as its left operand.
    @inline(__always)
    mutating func brIfI64GeUAcc(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(ireg >= sp[i64: immediate.rhs]) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }

    /// `br_if` on a condition that arrives in the accumulator.
    ///
    /// Only the low 32 bits are tested, exactly as `brIf` tests only `sp[i32:]`
    /// of its condition slot: a Wasm `i32` condition is what `br_if` takes, and
    /// the translator never routes a 64-bit value here.
    @inline(__always)
    mutating func brIfAcc(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(UInt32(truncatingIfNeeded: ireg) != 0) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// `br_if_not` on a condition that arrives in the accumulator. See `brIfAcc`.
    @inline(__always)
    mutating func brIfNotAcc(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(UInt32(truncatingIfNeeded: ireg) == 0) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
}
