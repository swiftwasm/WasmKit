// Fused float compare + branch whose left operand is the float accumulator
// (issue 012 stage 2).
//
// These are the `brIf{F64}{Eq,Ne,Lt,Le}` family of issue 019 with the left
// operand handed over in `freg` (`d0`) instead of loaded from a frame slot: the
// instruction that produced it wrote the register rather than the slot, so the
// pair costs one store and one load fewer and the branch's own handler is two
// instructions shorter.
//
// # Why ten opcodes rather than six
//
// The slot forms need only six per type because the translator is free to
// *swap* the two operands: `a > b` is emitted as `brIfF64Lt b, a`. Here the
// accumulated value is pinned on the left, so `gt` and `ge` need opcodes of
// their own. What still collapses is the `eq`/`ne` pair: `f64.ne` is defined as
// `!(a == b)`, so the two predicates are exact complements even under NaN and
// one opcode serves each at both polarities.
//
// | Wasm predicate (accumulator on the left) | `br_if` | `br_if_not` |
// |---|---|---|
// | `eq freg, y` | `brIfF64EqAcc`  | `brIfF64NeAcc`    |
// | `ne freg, y` | `brIfF64NeAcc`  | `brIfF64EqAcc`    |
// | `lt freg, y` | `brIfF64LtAcc`  | `brIfNotF64LtAcc` |
// | `le freg, y` | `brIfF64LeAcc`  | `brIfNotF64LeAcc` |
// | `gt freg, y` | `brIfF64GtAcc`  | `brIfNotF64GtAcc` |
// | `ge freg, y` | `brIfF64GeAcc`  | `brIfNotF64GeAcc` |
//
// # NaN
//
// `fcmp` on unordered operands sets `N=0, Z=0, C=1, V=1`. The bodies are
// written as the predicate itself (`!(a < b)`, never `a >= b`) and the compiler
// picks the condition code; the assembly is checked against this table, not
// assumed:
//
// | handler | taken when | NaN operand |
// |---|---|---|
// | `brIfF64EqAcc`    | `freg == y`    | **false** |
// | `brIfF64NeAcc`    | `freg != y`    | **true**  |
// | `brIfF64LtAcc`    | `freg < y`     | **false** |
// | `brIfF64LeAcc`    | `freg <= y`    | **false** |
// | `brIfF64GtAcc`    | `freg > y`     | **false** |
// | `brIfF64GeAcc`    | `freg >= y`    | **false** |
// | `brIfNotF64LtAcc` | `!(freg < y)`  | **true**  |
// | `brIfNotF64LeAcc` | `!(freg <= y)` | **true**  |
// | `brIfNotF64GtAcc` | `!(freg > y)`  | **true**  |
// | `brIfNotF64GeAcc` | `!(freg >= y)` | **true**  |
//
// Every handler keeps `brIf`'s real-branch shape (`_fastPath`, no `csel`); see
// `brIf` in `Control.swift` for the rationale.
extension Execution {
    /// Fused `f64.eq` + `br_if` reading the accumulator as its left operand.
    /// Not taken when either operand is NaN.
    @inline(__always)
    mutating func brIfF64EqAcc(sp: Sp, pc: Pc, freg: Double, immediate: Instruction.BrIfAccCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(freg == sp[f64: immediate.rhs]) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `f64.ne` + `br_if` reading the accumulator as its left operand,
    /// and the `br_if_not` form of `f64.eq`. Taken when either operand is NaN.
    @inline(__always)
    mutating func brIfF64NeAcc(sp: Sp, pc: Pc, freg: Double, immediate: Instruction.BrIfAccCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(freg != sp[f64: immediate.rhs]) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `f64.lt` + `br_if` reading the accumulator as its left operand.
    /// Not taken when either operand is NaN.
    @inline(__always)
    mutating func brIfF64LtAcc(sp: Sp, pc: Pc, freg: Double, immediate: Instruction.BrIfAccCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(freg < sp[f64: immediate.rhs]) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `f64.le` + `br_if` reading the accumulator as its left operand.
    /// Not taken when either operand is NaN.
    @inline(__always)
    mutating func brIfF64LeAcc(sp: Sp, pc: Pc, freg: Double, immediate: Instruction.BrIfAccCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(freg <= sp[f64: immediate.rhs]) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `f64.gt` + `br_if` reading the accumulator as its left operand.
    /// Not taken when either operand is NaN.
    @inline(__always)
    mutating func brIfF64GtAcc(sp: Sp, pc: Pc, freg: Double, immediate: Instruction.BrIfAccCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(freg > sp[f64: immediate.rhs]) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `f64.ge` + `br_if` reading the accumulator as its left operand.
    /// Not taken when either operand is NaN.
    @inline(__always)
    mutating func brIfF64GeAcc(sp: Sp, pc: Pc, freg: Double, immediate: Instruction.BrIfAccCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(freg >= sp[f64: immediate.rhs]) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `f64.lt` + `br_if_not` reading the accumulator as its left
    /// operand. **Taken** when either operand is NaN -- this is `!(a < b)`,
    /// which is *not* `a >= b`.
    @inline(__always)
    mutating func brIfNotF64LtAcc(sp: Sp, pc: Pc, freg: Double, immediate: Instruction.BrIfAccCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(!(freg < sp[f64: immediate.rhs])) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `f64.le` + `br_if_not` reading the accumulator as its left
    /// operand. **Taken** when either operand is NaN.
    @inline(__always)
    mutating func brIfNotF64LeAcc(sp: Sp, pc: Pc, freg: Double, immediate: Instruction.BrIfAccCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(!(freg <= sp[f64: immediate.rhs])) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `f64.gt` + `br_if_not` reading the accumulator as its left
    /// operand. **Taken** when either operand is NaN.
    @inline(__always)
    mutating func brIfNotF64GtAcc(sp: Sp, pc: Pc, freg: Double, immediate: Instruction.BrIfAccCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(!(freg > sp[f64: immediate.rhs])) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `f64.ge` + `br_if_not` reading the accumulator as its left
    /// operand. **Taken** when either operand is NaN.
    @inline(__always)
    mutating func brIfNotF64GeAcc(sp: Sp, pc: Pc, freg: Double, immediate: Instruction.BrIfAccCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(!(freg >= sp[f64: immediate.rhs])) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
}
