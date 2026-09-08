/// Fused compare + branch whose left operand is the accumulator and whose right
/// operand is a constant (issue 031).
///
/// The intersection of issue 003's immediate operands and issue 012's
/// accumulator: neither operand is read from a frame slot, so the whole
/// immediate -- constant and branch offset -- fits a single code slot and the
/// handler is the shortest conditional branch in the ISA. This is wasmi's
/// `BranchI64NotEq_Ri`, and it is what a counted loop's exit test wants once the
/// counter's producer leaves its value in `ireg`.
///
/// The accumulator is read at the *slot* width: an `i32` comparison names the
/// low half (`UInt32(truncatingIfNeeded:)`, i.e. `w4`), a 64-bit one the whole
/// register. The immediate widens exactly as `IntegerImmediate.swift` describes:
/// raw for `i32`, sign-extended for `i64`.
///
/// Every one of these keeps `brIf`'s shape: a `guard _fastPath(...)` so the
/// comparison stays a real conditional branch rather than being if-converted
/// into a `csel` (see the rationale on `Execution.brIf`).
extension Execution {
    /// Fused `i32.eq` against a constant + `br_if`, reading the accumulator as its left operand.
    @inline(__always)
    mutating func brIfI32EqAccImm(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccCmpImmOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(UInt32(truncatingIfNeeded: ireg) == immediate.i32) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i32.ne` against a constant + `br_if`, reading the accumulator as its left operand.
    @inline(__always)
    mutating func brIfI32NeAccImm(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccCmpImmOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(UInt32(truncatingIfNeeded: ireg) != immediate.i32) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i32.lt_s` against a constant + `br_if`, reading the accumulator as its left operand.
    @inline(__always)
    mutating func brIfI32LtSAccImm(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccCmpImmOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath((UInt32(truncatingIfNeeded: ireg)).signed < immediate.i32.signed) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i32.lt_u` against a constant + `br_if`, reading the accumulator as its left operand.
    @inline(__always)
    mutating func brIfI32LtUAccImm(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccCmpImmOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(UInt32(truncatingIfNeeded: ireg) < immediate.i32) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i32.gt_s` against a constant + `br_if`, reading the accumulator as its left operand.
    @inline(__always)
    mutating func brIfI32GtSAccImm(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccCmpImmOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath((UInt32(truncatingIfNeeded: ireg)).signed > immediate.i32.signed) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i32.gt_u` against a constant + `br_if`, reading the accumulator as its left operand.
    @inline(__always)
    mutating func brIfI32GtUAccImm(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccCmpImmOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(UInt32(truncatingIfNeeded: ireg) > immediate.i32) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i32.le_s` against a constant + `br_if`, reading the accumulator as its left operand.
    @inline(__always)
    mutating func brIfI32LeSAccImm(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccCmpImmOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath((UInt32(truncatingIfNeeded: ireg)).signed <= immediate.i32.signed) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i32.le_u` against a constant + `br_if`, reading the accumulator as its left operand.
    @inline(__always)
    mutating func brIfI32LeUAccImm(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccCmpImmOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(UInt32(truncatingIfNeeded: ireg) <= immediate.i32) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i32.ge_s` against a constant + `br_if`, reading the accumulator as its left operand.
    @inline(__always)
    mutating func brIfI32GeSAccImm(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccCmpImmOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath((UInt32(truncatingIfNeeded: ireg)).signed >= immediate.i32.signed) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i32.ge_u` against a constant + `br_if`, reading the accumulator as its left operand.
    @inline(__always)
    mutating func brIfI32GeUAccImm(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccCmpImmOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(UInt32(truncatingIfNeeded: ireg) >= immediate.i32) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i64.eq` against a constant + `br_if`, reading the accumulator as its left operand.
    @inline(__always)
    mutating func brIfI64EqAccImm(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccCmpImmOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(ireg == immediate.i64) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i64.ne` against a constant + `br_if`, reading the accumulator as its left operand.
    @inline(__always)
    mutating func brIfI64NeAccImm(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccCmpImmOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(ireg != immediate.i64) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i64.lt_s` against a constant + `br_if`, reading the accumulator as its left operand.
    @inline(__always)
    mutating func brIfI64LtSAccImm(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccCmpImmOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath((ireg).signed < immediate.i64.signed) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i64.lt_u` against a constant + `br_if`, reading the accumulator as its left operand.
    @inline(__always)
    mutating func brIfI64LtUAccImm(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccCmpImmOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(ireg < immediate.i64) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i64.gt_s` against a constant + `br_if`, reading the accumulator as its left operand.
    @inline(__always)
    mutating func brIfI64GtSAccImm(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccCmpImmOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath((ireg).signed > immediate.i64.signed) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i64.gt_u` against a constant + `br_if`, reading the accumulator as its left operand.
    @inline(__always)
    mutating func brIfI64GtUAccImm(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccCmpImmOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(ireg > immediate.i64) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i64.le_s` against a constant + `br_if`, reading the accumulator as its left operand.
    @inline(__always)
    mutating func brIfI64LeSAccImm(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccCmpImmOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath((ireg).signed <= immediate.i64.signed) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i64.le_u` against a constant + `br_if`, reading the accumulator as its left operand.
    @inline(__always)
    mutating func brIfI64LeUAccImm(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccCmpImmOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(ireg <= immediate.i64) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i64.ge_s` against a constant + `br_if`, reading the accumulator as its left operand.
    @inline(__always)
    mutating func brIfI64GeSAccImm(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccCmpImmOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath((ireg).signed >= immediate.i64.signed) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i64.ge_u` against a constant + `br_if`, reading the accumulator as its left operand.
    @inline(__always)
    mutating func brIfI64GeUAccImm(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccCmpImmOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(ireg >= immediate.i64) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
}

/// Fused bit-test + branch whose left operand is the accumulator (issue 031).
///
/// `ControlFusedAnd.swift`'s family with the tested value handed over in `ireg`
/// instead of loaded from a frame slot -- `json-parse`'s hottest loop ends in
/// `i32.shl` feeding `br_if_not.i32.and`, and without these the shift has to
/// write a slot the branch reads straight back. Both polarities are separate
/// opcodes for the reason `ControlFusedAnd` documents.
extension Execution {
    /// Fused `i32.and` + `br_if` reading the accumulator as its left operand: branch when `(ireg & rhs) != 0`.
    @inline(__always)
    mutating func brIfI32AndAcc(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(UInt32(truncatingIfNeeded: ireg) & sp[i32: immediate.rhs] != 0) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i32.and` against a constant + `br_if` reading the accumulator as its left operand.
    @inline(__always)
    mutating func brIfI32AndAccImm(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccCmpImmOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(UInt32(truncatingIfNeeded: ireg) & immediate.i32 != 0) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i32.and` + `br_if_not` reading the accumulator as its left operand: branch when `(ireg & rhs) == 0`.
    @inline(__always)
    mutating func brIfNotI32AndAcc(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(UInt32(truncatingIfNeeded: ireg) & sp[i32: immediate.rhs] == 0) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i32.and` against a constant + `br_if_not` reading the accumulator as its left operand.
    @inline(__always)
    mutating func brIfNotI32AndAccImm(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccCmpImmOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(UInt32(truncatingIfNeeded: ireg) & immediate.i32 == 0) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i64.and` + `br_if` reading the accumulator as its left operand: branch when `(ireg & rhs) != 0`.
    @inline(__always)
    mutating func brIfI64AndAcc(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(ireg & sp[i64: immediate.rhs] != 0) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i64.and` against a constant + `br_if` reading the accumulator as its left operand.
    @inline(__always)
    mutating func brIfI64AndAccImm(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccCmpImmOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(ireg & immediate.i64 != 0) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i64.and` + `br_if_not` reading the accumulator as its left operand: branch when `(ireg & rhs) == 0`.
    @inline(__always)
    mutating func brIfNotI64AndAcc(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(ireg & sp[i64: immediate.rhs] == 0) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i64.and` against a constant + `br_if_not` reading the accumulator as its left operand.
    @inline(__always)
    mutating func brIfNotI64AndAccImm(sp: Sp, pc: Pc, ireg: UInt64, immediate: Instruction.BrIfAccCmpImmOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(ireg & immediate.i64 == 0) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
}
