/// Fused "compare against a constant, then branch" handlers.
///
/// The immediate-operand counterpart of the `brIf{I32,I64}{Eq,Ne,...}` family in
/// `Control.swift`: the right operand is a constant carried in the instruction
/// rather than a constant-pool slot, so the handler makes one stack load instead
/// of two. See `IntegerImmediate.swift` for how the 32-bit immediate widens to
/// each operand type.
///
/// Every one of these keeps `brIf`'s shape: a `guard _fastPath(...)` so the
/// comparison stays a real conditional branch rather than being if-converted
/// into a `csel` (see the rationale on `Execution.brIf`).
extension Execution {
    /// Fused `i32.eq` against a constant + `br_if`.
    @inline(__always)
    mutating func brIfI32EqImm(sp: Sp, pc: Pc, immediate: Instruction.BrIfCmpImmOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(sp[i32: immediate.lhs] == immediate.i32) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i32.ne` against a constant + `br_if`.
    @inline(__always)
    mutating func brIfI32NeImm(sp: Sp, pc: Pc, immediate: Instruction.BrIfCmpImmOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(sp[i32: immediate.lhs] != immediate.i32) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i32.lt_s` against a constant + `br_if`.
    @inline(__always)
    mutating func brIfI32LtSImm(sp: Sp, pc: Pc, immediate: Instruction.BrIfCmpImmOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(sp[i32: immediate.lhs].signed < immediate.i32.signed) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i32.lt_u` against a constant + `br_if`.
    @inline(__always)
    mutating func brIfI32LtUImm(sp: Sp, pc: Pc, immediate: Instruction.BrIfCmpImmOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(sp[i32: immediate.lhs] < immediate.i32) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i32.gt_s` against a constant + `br_if`.
    @inline(__always)
    mutating func brIfI32GtSImm(sp: Sp, pc: Pc, immediate: Instruction.BrIfCmpImmOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(sp[i32: immediate.lhs].signed > immediate.i32.signed) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i32.gt_u` against a constant + `br_if`.
    @inline(__always)
    mutating func brIfI32GtUImm(sp: Sp, pc: Pc, immediate: Instruction.BrIfCmpImmOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(sp[i32: immediate.lhs] > immediate.i32) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i32.le_s` against a constant + `br_if`.
    @inline(__always)
    mutating func brIfI32LeSImm(sp: Sp, pc: Pc, immediate: Instruction.BrIfCmpImmOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(sp[i32: immediate.lhs].signed <= immediate.i32.signed) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i32.le_u` against a constant + `br_if`.
    @inline(__always)
    mutating func brIfI32LeUImm(sp: Sp, pc: Pc, immediate: Instruction.BrIfCmpImmOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(sp[i32: immediate.lhs] <= immediate.i32) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i32.ge_s` against a constant + `br_if`.
    @inline(__always)
    mutating func brIfI32GeSImm(sp: Sp, pc: Pc, immediate: Instruction.BrIfCmpImmOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(sp[i32: immediate.lhs].signed >= immediate.i32.signed) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i32.ge_u` against a constant + `br_if`.
    @inline(__always)
    mutating func brIfI32GeUImm(sp: Sp, pc: Pc, immediate: Instruction.BrIfCmpImmOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(sp[i32: immediate.lhs] >= immediate.i32) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i64.eq` against a constant + `br_if`.
    @inline(__always)
    mutating func brIfI64EqImm(sp: Sp, pc: Pc, immediate: Instruction.BrIfCmpImmOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(sp[i64: immediate.lhs] == immediate.i64) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i64.ne` against a constant + `br_if`.
    @inline(__always)
    mutating func brIfI64NeImm(sp: Sp, pc: Pc, immediate: Instruction.BrIfCmpImmOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(sp[i64: immediate.lhs] != immediate.i64) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i64.lt_s` against a constant + `br_if`.
    @inline(__always)
    mutating func brIfI64LtSImm(sp: Sp, pc: Pc, immediate: Instruction.BrIfCmpImmOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(sp[i64: immediate.lhs].signed < immediate.i64.signed) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i64.lt_u` against a constant + `br_if`.
    @inline(__always)
    mutating func brIfI64LtUImm(sp: Sp, pc: Pc, immediate: Instruction.BrIfCmpImmOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(sp[i64: immediate.lhs] < immediate.i64) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i64.gt_s` against a constant + `br_if`.
    @inline(__always)
    mutating func brIfI64GtSImm(sp: Sp, pc: Pc, immediate: Instruction.BrIfCmpImmOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(sp[i64: immediate.lhs].signed > immediate.i64.signed) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i64.gt_u` against a constant + `br_if`.
    @inline(__always)
    mutating func brIfI64GtUImm(sp: Sp, pc: Pc, immediate: Instruction.BrIfCmpImmOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(sp[i64: immediate.lhs] > immediate.i64) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i64.le_s` against a constant + `br_if`.
    @inline(__always)
    mutating func brIfI64LeSImm(sp: Sp, pc: Pc, immediate: Instruction.BrIfCmpImmOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(sp[i64: immediate.lhs].signed <= immediate.i64.signed) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i64.le_u` against a constant + `br_if`.
    @inline(__always)
    mutating func brIfI64LeUImm(sp: Sp, pc: Pc, immediate: Instruction.BrIfCmpImmOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(sp[i64: immediate.lhs] <= immediate.i64) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i64.ge_s` against a constant + `br_if`.
    @inline(__always)
    mutating func brIfI64GeSImm(sp: Sp, pc: Pc, immediate: Instruction.BrIfCmpImmOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(sp[i64: immediate.lhs].signed >= immediate.i64.signed) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i64.ge_u` against a constant + `br_if`.
    @inline(__always)
    mutating func brIfI64GeUImm(sp: Sp, pc: Pc, immediate: Instruction.BrIfCmpImmOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(sp[i64: immediate.lhs] >= immediate.i64) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
}

/// The immediate-operand form of the fused bit-test branches in
/// `ControlFusedAnd.swift`: the mask is carried in the instruction rather than
/// read from a constant-pool slot.
///
/// A bit test is almost always against a literal mask, so without these the
/// immediate-operand `and` and the fused bit-test branch would exclude each
/// other.
extension Execution {
    /// Fused `i32.and` against a constant + `br_if`: branch when `(lhs & imm) != 0`.
    @inline(__always)
    mutating func brIfI32AndImm(sp: Sp, pc: Pc, immediate: Instruction.BrIfCmpImmOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(sp[i32: immediate.lhs] & immediate.i32 != 0) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }

    /// Fused `i32.and` against a constant + `br_if_not`: branch when `(lhs & imm) == 0`.
    @inline(__always)
    mutating func brIfNotI32AndImm(sp: Sp, pc: Pc, immediate: Instruction.BrIfCmpImmOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for the rationale.
        guard _fastPath(sp[i32: immediate.lhs] & immediate.i32 == 0) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }

    /// Fused `i64.and` against a constant + `br_if`: branch when `(lhs & imm) != 0`.
    @inline(__always)
    mutating func brIfI64AndImm(sp: Sp, pc: Pc, immediate: Instruction.BrIfCmpImmOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for the rationale.
        guard _fastPath(sp[i64: immediate.lhs] & immediate.i64 != 0) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }

    /// Fused `i64.and` against a constant + `br_if_not`: branch when `(lhs & imm) == 0`.
    @inline(__always)
    mutating func brIfNotI64AndImm(sp: Sp, pc: Pc, immediate: Instruction.BrIfCmpImmOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for the rationale.
        guard _fastPath(sp[i64: immediate.lhs] & immediate.i64 == 0) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
}
