/// > Note:
/// <https://webassembly.github.io/spec/core/syntax/instructions.html#variable-instructions>
extension Execution {
    /// `global.get` on a global whose value fits a single 64-bit stack slot.
    ///
    /// The global's shape is fixed by its type, so the translator picks this
    /// handler for every non-`v128` global and the handler is a plain slot copy:
    /// no tag test and no type load. See `globalGetV128` for the wide form.
    mutating func globalGet(sp: Sp, immediate: Instruction.GlobalAndVRegOperand) {
        immediate.global.withValue {
            sp[immediate.reg] = UntypedValue(storage: $0.rawStorage.lo)
        }
    }
    mutating func globalSet(sp: Sp, immediate: Instruction.GlobalAndVRegOperand) {
        immediate.global.withValue {
            $0.rawStorage.lo = sp[immediate.reg].storage
        }
    }
    mutating func globalGetV128(sp: Sp, immediate: Instruction.GlobalAndVRegOperand) {
        immediate.global.withValue {
            let raw = $0.rawStorage
            sp[immediate.reg] = UntypedValue(storage: raw.lo)
            sp[immediate.regHi] = UntypedValue(storage: raw.hi)
        }
    }
    mutating func globalSetV128(sp: Sp, immediate: Instruction.GlobalAndVRegOperand) {
        immediate.global.withValue {
            $0.rawStorage = V128Storage(lo: sp[immediate.reg].storage, hi: sp[immediate.regHi].storage)
        }
    }

    mutating func copyStack(sp: Sp, immediate: Instruction.CopyStackOperand) {
        sp[immediate.dest] = sp[immediate.source]
    }

    /// Two register copies in one dispatch (issue 034).
    ///
    /// Both sources are read before either destination is written. That is the
    /// same result as running the copies in order because the translator refuses
    /// to pair them when the second reads what the first writes
    /// (`emitCopyStack`), and writing it this way lets the two load/store pairs
    /// overlap instead of being ordered by a compiler-visible dependency.
    @inline(__always)
    mutating func copyStack2(sp: Sp, immediate: Instruction.CopyStack2Operand) {
        let value0 = sp[immediate.source0]
        let value1 = sp[immediate.source1]
        sp[immediate.dest0] = value0
        sp[immediate.dest1] = value1
    }
}

/// > Note:
/// <https://webassembly.github.io/spec/core/exec/instructions.html#reference-instructions>
extension Execution {
    mutating func refNull(sp: Sp, immediate: Instruction.RefNullOperand) {
        let value: Value
        switch immediate.type {
        case .externRef:
            value = .ref(.extern(nil))
        case .funcRef:
            value = .ref(.function(nil))
        case .exnRef:
            value = .ref(.exception(nil))
        }
        sp[immediate.result] = UntypedValue(value)
    }
    mutating func refIsNull(sp: Sp, immediate: Instruction.RefIsNullOperand) {
        let value = sp[immediate.value]

        let result: Value
        if value.isNullRef {
            result = .i32(1)
        } else {
            result = .i32(0)
        }
        sp[immediate.result] = UntypedValue(result)
    }
    mutating func refFunc(sp: Sp, immediate: Instruction.RefFuncOperand) {
        let function = currentInstance(sp: sp).functions[Int(immediate.index)]
        sp[immediate.result] = UntypedValue(.ref(.function(from: function)))
    }
}

/// > Note:
/// <https://webassembly.github.io/spec/core/exec/instructions.html#numeric-instructions>
extension Execution {
    @inline(__always)
    mutating func const32(sp: Sp, immediate: Instruction.Const32Operand) {
        sp[immediate.result] = UntypedValue(storage32: immediate.value)
    }
    @inline(__always)
    mutating func const64(sp: Sp, immediate: Instruction.Const64Operand) {
        sp[immediate.result] = immediate.value
    }
}

/// > Note:
/// <https://webassembly.github.io/spec/core/exec/instructions.html#parametric-instructions>
extension Execution {
    /// `sp[result] = sp[condition] != 0 ? sp[onTrue] : sp[onFalse]`.
    ///
    /// The **register** is selected and the value loaded once, so the load is a
    /// plain `ldr x9, [x0, x9]` like every other value-stack read. Loading both
    /// candidates and selecting the value instead (issue 029) let LLVM re-sink
    /// the two loads under the `csel` and select their *addresses*, which it
    /// built with two shifted-operand `add`s (`add x10, x0, x10, asr #48`) --
    /// depipelined ALU ops (Guide A.1 class ALU `[2]`) feeding a `ldr x9, [x9]`
    /// that is not the "simple base + offset" form the enhanced store-to-load
    /// forwarding path requires (§5.6.12). Issue 040. One instruction fewer, too.
    ///
    /// Issue 029's warning about selecting the index no longer applies: back
    /// then a `VReg` was a slot *index* that still had to be scaled, so LLVM
    /// `csel`ed a shift amount out of the immediate word; since issue 017 a
    /// `VReg` is a pre-shifted byte offset and both candidates come out of the
    /// word with one `sbfx`/`asr` each.
    ///
    /// A `csel` is right here where it is wrong in `brIf`: this is a data move,
    /// not a control-flow decision, so there is no branch to predict (AGENTS.md,
    /// Guide 5.4.5).
    @inline(__always)
    mutating func select(sp: Sp, immediate: Instruction.SelectOperand) {
        let flag = sp[i32: immediate.condition]
        let reg = flag != 0 ? immediate.onTrue : immediate.onFalse
        sp[immediate.result] = sp[reg]
    }

    /// `select` with the condition handed over in the accumulator.
    ///
    /// 83% of CoreMark's `select`s test a value the immediately preceding
    /// instruction produced (issue 029). When that producer has an accumulator
    /// form the translator rewinds it into that form and emits this instead, so
    /// the condition never reaches a frame slot: the producer loses its store
    /// and its result register, and this handler loses the condition load.
    @inline(__always)
    mutating func selectAcc(sp: Sp, ireg: UInt64, immediate: Instruction.AccSelectOperand) {
        let reg = UInt32(truncatingIfNeeded: ireg) != 0 ? immediate.onTrue : immediate.onFalse
        sp[immediate.result] = sp[reg]
    }
}
