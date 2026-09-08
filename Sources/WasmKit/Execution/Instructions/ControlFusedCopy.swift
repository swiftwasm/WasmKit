/// Fused `copyStack` + branch handlers.
///
/// A block or branch edge that carries values materializes them with
/// `copyStack`s emitted immediately before the branch (or, for a `br_if` with a
/// landing pad, as the last instructions of the pad), so `copy ; br*` is one of
/// the most frequent adjacencies in translated code. In both positions the copy
/// is unconditional relative to the branch -- it is straight-line code that the
/// branch is only ever reached through -- so the fused handler simply performs
/// the copy and then branches exactly as the pair did.
///
/// The immediate is `copyStack`'s slot followed by `brIf`'s, so each half
/// compiles to the same machine code the instruction it replaces did; the win
/// is one dispatch and one code slot.
///
/// These live in their own file rather than in `Control.swift` to keep the diff
/// of this change out of that file.
extension Execution {
    /// `copyStack` followed by `br_if`.
    ///
    /// The condition is read *before* the copy even though the pair read it
    /// after. That is not a reordering: the translator rewrites `condition` to
    /// the copy's `source` whenever it would otherwise be the copy's `dest`
    /// (the only slot the copy changes, and one that holds exactly `source`
    /// afterwards), so `condition` is never a slot this instruction writes.
    ///
    /// Writing it this way is what keeps the guest branch a real branch. With
    /// the store first, the offset load -- which the compiler cannot sink below
    /// a store it must assume may alias the immediate -- ends up available on
    /// both paths, and LLVM if-converts the whole thing into two `csel`s (see
    /// `brIf` in Control.swift, and the 30-50% regression the wasmi 2.0 post
    /// reports from exactly that shape).
    @inline(__always)
    mutating func brIfCopy(sp: Sp, pc: Pc, immediate: Instruction.BrIfCopyOperand) -> (Pc, CodeSlot) {
        guard _fastPath(sp[i32: immediate.condition] != 0) else {
            sp[immediate.dest] = sp[immediate.source]
            return pc.next()
        }
        sp[immediate.dest] = sp[immediate.source]
        return pc.advanced(by: Int(immediate.offset)).next()
    }

    /// `copyStack` followed by `br_if_not`. See ``brIfCopy(sp:pc:immediate:)``.
    @inline(__always)
    mutating func brIfNotCopy(sp: Sp, pc: Pc, immediate: Instruction.BrIfCopyOperand) -> (Pc, CodeSlot) {
        guard _fastPath(sp[i32: immediate.condition] == 0) else {
            sp[immediate.dest] = sp[immediate.source]
            return pc.next()
        }
        sp[immediate.dest] = sp[immediate.source]
        return pc.advanced(by: Int(immediate.offset)).next()
    }

    /// `copyStack` followed by `br`.
    @inline(__always)
    mutating func brCopy(sp: Sp, pc: Pc, immediate: Instruction.BrCopyOperand) -> (Pc, CodeSlot) {
        sp[immediate.dest] = sp[immediate.source]
        return pc.advanced(by: Int(immediate.offset)).next()
    }
}
