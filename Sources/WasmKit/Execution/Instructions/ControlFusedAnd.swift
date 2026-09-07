/// Fused bit-test + conditional branch handlers.
///
/// `if x & mask != 0` -- a bitset read, a flag check, a hashbrown control-byte
/// match -- lowers to `i32.and` followed by `br_if`, with the `and`'s result a
/// value-stack temporary that the branch immediately pops. These four opcodes
/// do the test inside the branch, which removes a store, a load and a dispatch
/// per site (wasmi's `branch_i32_{and,not_and}` family).
///
/// Both polarities are separate opcodes: the complement of `(x & y) != 0` is
/// not another bit test but the same test with the branch inverted, so unlike
/// the integer compare+branch forms there is nothing for the translator to
/// flip. The two bodies are not duplicates of each other (or of anything else),
/// so no `handlerIdentity` sharing is needed.
///
/// The 64-bit forms are not redundant with the 32-bit ones: `brIf` and the
/// `i32` handlers read `sp[i32:]`, the low half of the slot, and
/// `0x1_0000_0000 & 0x1_0000_0000` is non-zero with a zero low half.
extension Execution {
    /// Fused `i32.and` + `br_if`: branch when `(lhs & rhs) != 0`.
    @inline(__always)
    mutating func brIfI32And(sp: Sp, pc: Pc, immediate: Instruction.BrIfCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` in Control.swift for why this must stay a real
        // branch and not be if-converted into a `csel`.
        guard _fastPath(sp[i32: immediate.lhs] & sp[i32: immediate.rhs] != 0) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }

    /// Fused `i32.and` + `br_if_not`: branch when `(lhs & rhs) == 0`.
    @inline(__always)
    mutating func brIfNotI32And(sp: Sp, pc: Pc, immediate: Instruction.BrIfCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` in Control.swift for the rationale.
        guard _fastPath(sp[i32: immediate.lhs] & sp[i32: immediate.rhs] == 0) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }

    /// Fused `i64.and` + `br_if`: branch when `(lhs & rhs) != 0`.
    @inline(__always)
    mutating func brIfI64And(sp: Sp, pc: Pc, immediate: Instruction.BrIfCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` in Control.swift for the rationale.
        guard _fastPath(sp[i64: immediate.lhs] & sp[i64: immediate.rhs] != 0) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }

    /// Fused `i64.and` + `br_if_not`: branch when `(lhs & rhs) == 0`.
    @inline(__always)
    mutating func brIfNotI64And(sp: Sp, pc: Pc, immediate: Instruction.BrIfCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` in Control.swift for the rationale.
        guard _fastPath(sp[i64: immediate.lhs] & sp[i64: immediate.rhs] == 0) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
}
