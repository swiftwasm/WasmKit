import Foundation

/// A utility to generate internal VM instruction related code.
enum VMGen {

    static func camelCase(pascalCase: String) -> String {
        let first = pascalCase.first!.lowercased()
        return first + pascalCase.dropFirst()
    }

    static func pascalCase(camelCase: String) -> String {
        let first = camelCase.first!.uppercased()
        return first + camelCase.dropFirst()
    }

    static func snakeCase(pascalCase: String) -> String {
        var result = ""
        for (i, c) in pascalCase.enumerated() {
            if i > 0, c.isUppercase {
                result += "_"
            }
            result.append(c.lowercased())
        }
        return result
    }

    static func alignUp(_ size: Int, to alignment: Int) -> Int {
        (size + alignment - 1) / alignment * alignment
    }

    /// Maps every instruction name to the instruction that owns the handler body it runs.
    ///
    /// Instructions that declare the same `handlerIdentity` compile to bit-identical
    /// handler bodies; the first one in instruction order becomes the canonical owner
    /// and the rest are aliases of it. Instructions without an identity, and the
    /// canonical member of each group, map to themselves.
    ///
    /// Both threading models must agree on this mapping: the direct-threaded handler
    /// table and the token-threaded dispatcher are generated from it, so an alias can
    /// never end up running a different body depending on the threading model.
    static func canonicalHandlerOwners(instructions: [Instruction]) -> [String: Instruction] {
        var canonicalOfIdentity: [String: Instruction] = [:]
        var owners: [String: Instruction] = [:]
        for inst in instructions {
            guard let identity = inst.handlerIdentity else {
                owners[inst.name] = inst
                continue
            }
            precondition(
                !inst.isControl,
                "\(inst.name): control instructions must not share a handler; the debugger maps head slots back to opcode IDs"
            )
            guard let canonical = canonicalOfIdentity[identity] else {
                canonicalOfIdentity[identity] = inst
                owners[inst.name] = inst
                continue
            }
            precondition(
                canonical.mayThrow == inst.mayThrow && canonical.mayUpdatePc == inst.mayUpdatePc
                    && canonical.mayUpdateFrame == inst.mayUpdateFrame
                    && canonical.mayDispatchToTrap == inst.mayDispatchToTrap
                    && canonical.immediate?.type == inst.immediate?.type,
                "\(inst.name) and \(canonical.name) claim the same handler identity '\(identity)' but have different handler shapes"
            )
            owners[inst.name] = canonical
        }
        return owners
    }

    /// The execution parameters the generated `execute_*` / `executeToken_*` wrapper of
    /// `inst` takes, as `inout` pointers.
    ///
    /// `sp`/`pc`/`md`/`ms` are always there; the accumulators (`ireg`/`freg`) only for a
    /// handler whose Swift body actually uses one. The *ABI* of `wasmkit_tc_exec` is
    /// uniform -- every trampoline receives and forwards both accumulators -- but a
    /// wrapper that does not name them would otherwise force the trampoline to
    /// materialize two more allocas to take their addresses, which costs real
    /// instructions in the few handlers whose Swift body is not inlined into the
    /// trampoline.
    static func wrapperParameters(of inst: Instruction) -> [ExecutionParameter] {
        var params: [ExecutionParameter] = [.sp, .pc, .md, .ms]
        if inst.useIreg != .none { params.append(.ireg) }
        if inst.useFreg != .none { params.append(.freg) }
        return params
    }

    static func generateDispatcher(instructions: [Instruction]) -> String {
        let owners = canonicalHandlerOwners(instructions: instructions)
        let doExecuteParams: [Instruction.Parameter] =
            [("opcode", "OpcodeID", false)]
            + ExecutionParameter.allCases.map { ($0.label, $0.type, true) }
        var output = """
            extension Execution {

                /// Execute an instruction identified by the opcode.
                /// Note: This function is only used when using token threading model.
                @inline(__always)
                mutating func doExecute(_ \(doExecuteParams.map { "\($0.label): \($0.isInout ? "inout " : "")\($0.type)" }.joined(separator: ", "))) throws -> CodeSlot {
                    switch opcode {
            """

        for (opcode, inst) in instructions.enumerated() {
            let owner = owners[inst.name]!
            let tryPrefix = inst.mayThrow || inst.mayDispatchToTrap ? "try " : ""
            let prefix = inst.mayDispatchToTrap ? "executeToken_" : "execute_"
            let args = wrapperParameters(of: owner).map { "\($0.label): &\($0.label)" }
            if owner.name != inst.name {
                output += """

                            // \(inst.name) shares \(owner.name)'s handler body; see Instruction.handlerIdentity
                    """
            }
            output += """

                        case \(opcode): return \(tryPrefix)self.\(prefix)\(owner.name)(\(args.joined(separator: ", ")))
                """
        }
        output += """

                    default: preconditionFailure("Unknown instruction!?")

                    }
                }
            }
            """
        return output
    }

    static func generateBasicInstImplementations() -> [String: String] {
        var inlineImpls: [String: String] = [:]
        for op in intBinOps + floatBinOps {
            // `lhsSlot`/`resultSlot` are the value types except where an `f32`
            // operation reads and writes its slots through the two-lane accessor; see
            // `VMSpec.f32LaneSafeBinOps`.
            inlineImpls[op.instruction.name] = """
            sp.pointee[\(op.resultSlot): immediate.result] = \(op.mayThrow ? "try " : "")sp.pointee[\(op.lhsSlot): immediate.lhs].\(camelCase(pascalCase: op.op))(sp.pointee[\(op.rhsSlot): immediate.rhs])
            """
        }
        for op in intBinImmInsts + intCmpImmInsts {
            // `immediate.i32` / `immediate.i64` widen the 4-byte immediate to the
            // operand type (sign-extending for `i64`); see `BinaryImmOperand`.
            inlineImpls[op.instruction.name] = """
            sp.pointee[\(op.resultType): immediate.result] = sp.pointee[\(op.type): immediate.lhs].\(camelCase(pascalCase: op.op))(immediate.\(op.type))
            """
        }
        for op in intBinImmInsts {
            // The accumulator holds the value in the *slot* representation; see
            // `intAccBinOps` for why that costs nothing on AArch64.
            let method = camelCase(pascalCase: op.op)
            let value = "sp.pointee[\(op.type): immediate.lhs].\(method)(immediate.\(op.type))"
            let stored = op.type == "i32" ? "UInt64(\(value))" : value
            inlineImpls[op.toAccName] = """
            ireg.pointee = \(stored)
            """
            // Issue 031: the same operation, writing its frame slot as well.
            // The result is bound to a `let` so the store and the register move
            // share one computation; the slot write is the plain instruction's,
            // byte for byte.
            inlineImpls[op.toAccAndSlotName] = """
                let result = \(value)
                        sp.pointee[\(op.type): immediate.result] = result
                        ireg.pointee = \(op.type == "i32" ? "UInt64(result)" : "result")
                """
        }
        for op in floatBinBinOps {
            // The intermediate is bound to a `let` and both operations use the
            // ordinary `+`/`-`/`*`, so LLVM rounds each one separately: Wasm
            // forbids contracting this into an `fmadd`. Verified in the handler
            // assembly (`fmul` + `fadd`, never `fmadd`/`fmla`).
            inlineImpls[op.instruction.name] = """
                let intermediate = sp.pointee[\(op.slot): immediate.x].\(camelCase(pascalCase: op.op1))(sp.pointee[\(op.slot): immediate.y])
                        sp.pointee[\(op.slot): immediate.result] = intermediate.\(camelCase(pascalCase: op.op2))(sp.pointee[\(op.slot): immediate.z])
                """
        }
        for op in intBinBinOps {
            // The intermediate is bound to a `let`, so LLVM keeps it in a
            // register and emits the two ALU operations back to back. Both
            // halves call the same `RawUnsignedInteger` helpers the unfused
            // instructions do, so wrapping and shift-amount masking are
            // identical by construction.
            let second =
                op.reversed
                ? "sp.pointee[\(op.type): immediate.z].\(camelCase(pascalCase: op.op2))(intermediate)"
                : "intermediate.\(camelCase(pascalCase: op.op2))(sp.pointee[\(op.type): immediate.z])"
            inlineImpls[op.instruction.name] = """
                let intermediate = sp.pointee[\(op.type): immediate.x].\(camelCase(pascalCase: op.op1))(sp.pointee[\(op.type): immediate.y])
                        sp.pointee[\(op.type): immediate.result] = \(second)
                """
        }
        for op in intAccBinOps {
            // The accumulator holds the value in the *slot* representation, so
            // an `i32` is zero-extended into the 64-bit register exactly as
            // `sp[i32:]` stores it. On AArch64 both directions are free: a
            // `w`-register write zeroes the upper half, and reading the low half
            // is just naming `w4` instead of `x4`.
            let load = op.type == "i32" ? "UInt32(truncatingIfNeeded: ireg.pointee)" : "ireg.pointee"
            func store(_ expression: String) -> String {
                op.type == "i32" ? "UInt64(\(expression))" : expression
            }
            let method = camelCase(pascalCase: op.op)
            inlineImpls[op.toAccName] = """
                ireg.pointee = \(store("sp.pointee[\(op.type): immediate.lhs].\(method)(sp.pointee[\(op.type): immediate.rhs])"))
                """
            inlineImpls[op.fromAccName] = """
                sp.pointee[\(op.type): immediate.result] = \(load).\(method)(sp.pointee[\(op.type): immediate.operand])
                """
            inlineImpls[op.inAccName] = """
                ireg.pointee = \(store("\(load).\(method)(sp.pointee[\(op.type): immediate.operand])"))
                """
            // Stage 1b: the result goes to the slot *and* stays in the
            // accumulator, so a loop-carried chain never reads memory.
            inlineImpls[op.fromAccToAccName] = """
                let result = \(load).\(method)(sp.pointee[\(op.type): immediate.operand])
                        sp.pointee[\(op.type): immediate.result] = result
                        ireg.pointee = \(store("result"))
                """
            // Issue 031: the head of a chain whose value is *also* read later.
            // One `str` more than `toAcc`, and the consumer loses an operand
            // load and a store-to-load forwarding hop.
            inlineImpls[op.toAccAndSlotName] = """
                let result = sp.pointee[\(op.type): immediate.lhs].\(method)(sp.pointee[\(op.type): immediate.rhs])
                        sp.pointee[\(op.type): immediate.result] = result
                        ireg.pointee = \(store("result"))
                """
        }

        inlineImpls["accToSlot"] = """
            sp.pointee[immediate.result] = UntypedValue(storage: ireg.pointee)
            """

        inlineImpls["slotToAcc"] = """
            ireg.pointee = sp.pointee[immediate.operand].storage
            """

        // Issue 012 stage 2: the float accumulator `freg`.
        //
        // `freg` is a `Double` in `d0`, so it holds the value itself rather
        // than a bit pattern: there is no widening or narrowing anywhere on
        // these paths and each body is the one IEEE-754 operation the plain
        // instruction performs, on the same two `Double`s.
        for op in floatAccBinOps {
            let method = camelCase(pascalCase: op.op)
            inlineImpls[op.toAccName] = """
                freg.pointee = sp.pointee[\(op.type): immediate.lhs].\(method)(sp.pointee[\(op.type): immediate.rhs])
                """
            inlineImpls[op.fromAccName] = """
                sp.pointee[\(op.type): immediate.result] = freg.pointee.\(method)(sp.pointee[\(op.type): immediate.operand])
                """
            inlineImpls[op.inAccName] = """
                freg.pointee = freg.pointee.\(method)(sp.pointee[\(op.type): immediate.operand])
                """
            guard !op.isCommutative else { continue }
            // The reversed forms: the accumulated value is the *right* operand.
            inlineImpls[op.fromAccRevName] = """
                sp.pointee[\(op.type): immediate.result] = sp.pointee[\(op.type): immediate.operand].\(method)(freg.pointee)
                """
            inlineImpls[op.inAccRevName] = """
                freg.pointee = sp.pointee[\(op.type): immediate.operand].\(method)(freg.pointee)
                """
        }
        for op in floatBinBinOps {
            guard let inst = op.toAccInstruction else { continue }
            // Same shape as the slot-writing superinstruction: the intermediate
            // is bound to a `let` and both operations use the ordinary
            // operator, so LLVM rounds each separately and never contracts.
            inlineImpls[inst.name] = """
                let intermediate = sp.pointee[\(op.type): immediate.x].\(camelCase(pascalCase: op.op1))(sp.pointee[\(op.type): immediate.y])
                        freg.pointee = intermediate.\(camelCase(pascalCase: op.op2))(sp.pointee[\(op.type): immediate.z])
                """
        }
        for op in floatAccUnaryOps {
            inlineImpls["\(op.name)ToAcc"] = """
                freg.pointee = sp.pointee[\(op.inputType): immediate.operand].\(camelCase(pascalCase: op.op))
                """
        }
        inlineImpls["f64LoadToFAcc"] = """
        if let trap = memoryLoadToFAcc(sp: sp.pointee, md: md.pointee, ms: ms.pointee, freg: &freg.pointee, loadOperand: immediate) { %TRAP% }
        """
        inlineImpls["f64LoadFromAccToFAcc"] = """
        if let trap = memoryLoadFromAccToFAcc(md: md.pointee, ms: ms.pointee, ireg: ireg.pointee, freg: &freg.pointee, loadOperand: immediate) { %TRAP% }
        """
        inlineImpls["f64StoreFromFAcc"] = """
        if let trap = memoryStoreFromFAcc(sp: sp.pointee, md: md.pointee, ms: ms.pointee, freg: freg.pointee, storeOperand: immediate) { %TRAP% }
        """

        inlineImpls["globalGetToAcc"] = """
            ireg.pointee = immediate.global.withValue { $0.rawStorage.lo }
            """

        for op in intUnaryInsts + floatUnaryOps {
            if op.mayDispatchToTrap {
                // The trapping `trunc` family. The conversion writes the result slot
                // itself and returns the trap to dispatch to, so the handler has two
                // exits and no `throw`; see `ConversionTrap`.
                inlineImpls[op.instruction.name] = """
                if let trap = sp.pointee[\(op.inputSlot): immediate.input].\(camelCase(pascalCase: op.op))({ sp.pointee[\(op.resultSlot): immediate.result] = $0 }) { %TRAP% }
                """
                continue
            }
            inlineImpls[op.instruction.name] = """
            sp.pointee[\(op.resultSlot): immediate.result] = \(op.mayThrow ? "try " : "")sp.pointee[\(op.inputSlot): immediate.input].\(camelCase(pascalCase: op.op))
            """
        }

        for op in memoryLoadOps {
            inlineImpls[op.instruction.name] = """
            if let trap = memoryLoad(sp: sp.pointee, md: md.pointee, ms: ms.pointee, loadOperand: immediate, loadAs: \(op.loadAs).self, castToValue: { \(op.castToValue) }) { %TRAP% }
            """
        }
        for op in memoryStoreOps {
            inlineImpls[op.instruction.name] = """
            if let trap = memoryStore(sp: sp.pointee, md: md.pointee, ms: ms.pointee, storeOperand: immediate, castFromValue: { \(op.castFromValue) }) { %TRAP% }
            """
        }

        for op in memoryLoadOps {
            inlineImpls[op.narrowInstruction.name] = """
            if let trap = memoryLoadNarrow(sp: sp.pointee, md: md.pointee, ms: ms.pointee, loadOperand: immediate, loadAs: \(op.loadAs).self, castToValue: { \(op.castToValue) }) { %TRAP% }
            """
        }
        for op in memoryStoreOps {
            inlineImpls[op.narrowInstruction.name] = """
            if let trap = memoryStoreNarrow(sp: sp.pointee, md: md.pointee, ms: ms.pointee, storeOperand: immediate, castFromValue: { \(op.castFromValue) }) { %TRAP% }
            """
        }

        // Issue 012 stage 3: the accumulator forms of the narrow loads and stores.
        for op in memoryLoadOps {
            inlineImpls[op.toAccInstruction.name] = """
            if let trap = memoryLoadToAcc(sp: sp.pointee, md: md.pointee, ms: ms.pointee, ireg: &ireg.pointee, loadOperand: immediate, loadAs: \(op.loadAs).self, castToValue: { \(op.castToValue) }) { %TRAP% }
            """
            inlineImpls[op.fromAccInstruction.name] = """
            if let trap = memoryLoadFromAcc(sp: sp.pointee, md: md.pointee, ms: ms.pointee, ireg: ireg.pointee, loadOperand: immediate, loadAs: \(op.loadAs).self, castToValue: { \(op.castToValue) }) { %TRAP% }
            """
            inlineImpls[op.inAccInstruction.name] = """
            if let trap = memoryLoadInAcc(md: md.pointee, ms: ms.pointee, ireg: &ireg.pointee, loadOperand: immediate, loadAs: \(op.loadAs).self, castToValue: { \(op.castToValue) }) { %TRAP% }
            """
            // Issue 031: the loaded value goes to its frame slot *and* stays in
            // the accumulator for the instruction that pops it next.
            inlineImpls[op.toAccAndSlotInstruction.name] = """
            if let trap = memoryLoadToAccAndSlot(sp: sp.pointee, md: md.pointee, ms: ms.pointee, ireg: &ireg.pointee, loadOperand: immediate, loadAs: \(op.loadAs).self, castToValue: { \(op.castToValue) }) { %TRAP% }
            """
        }
        for op in memoryStoreOps {
            inlineImpls[op.fromAccInstruction.name] = """
            if let trap = memoryStoreFromAcc(sp: sp.pointee, md: md.pointee, ms: ms.pointee, ireg: ireg.pointee, storeOperand: immediate, castFromValue: { \(op.castFromValue) }) { %TRAP% }
            """
            inlineImpls[op.addrFromAccInstruction.name] = """
            if let trap = memoryStoreAddrFromAcc(sp: sp.pointee, md: md.pointee, ms: ms.pointee, ireg: ireg.pointee, storeOperand: immediate, castFromValue: { \(op.castFromValue) }) { %TRAP% }
            """
        }

        // Issue 049: the narrow load with the `copyStack` that fed it folded in.
        // The copied value is the pointer slot the load reads anyway, so the
        // body is the plain narrow load's plus one store.
        for op in memoryLoadOps {
            inlineImpls[op.withCopyInstruction.name] = """
            if let trap = memoryLoadNarrowWithCopy(sp: sp.pointee, md: md.pointee, ms: ms.pointee, loadOperand: immediate, loadAs: \(op.loadAs).self, castToValue: { \(op.castToValue) }) { %TRAP% }
            """
        }

        // Issue 049: `select` whose condition is a comparison. The *register* of
        // the chosen candidate is selected and loaded once, exactly as `select`
        // does (issue 040); the comparison's boolean never exists as a value.
        for type in intValueTypes {
            for op in selectCmpOps {
                inlineImpls["select\(type.uppercased())\(op)"] = """
                    let reg = sp.pointee[\(type): immediate.lhs].\(camelCase(pascalCase: op))(sp.pointee[\(type): immediate.rhs]) != 0 ? immediate.onTrue : immediate.onFalse
                            sp.pointee[immediate.result] = sp.pointee[reg]
                    """
            }
            for op in selectCmpImmOps {
                // `immediate.i32` / `immediate.i64` widen the 4-byte immediate to
                // the operand type (sign-extending for `i64`).
                inlineImpls["select\(type.uppercased())\(op)Imm"] = """
                    let reg = sp.pointee[\(type): immediate.lhs].\(camelCase(pascalCase: op))(immediate.\(type)) != 0 ? immediate.onTrue : immediate.onFalse
                            sp.pointee[immediate.result] = sp.pointee[reg]
                    """
            }
        }

        for op in memoryAtomicLoadOps {
            inlineImpls[op.atomicInstruction.name] = """
            if let trap = atomicLoad(sp: sp.pointee, md: md.pointee, ms: ms.pointee, loadOperand: immediate, loadAs: \(op.loadAs).self, castToValue: { \(op.castToValue) }) { %TRAP% }
            """
        }
        for op in memoryAtomicStoreOps {
            inlineImpls[op.atomicInstruction.name] = """
            if let trap = atomicStore(sp: sp.pointee, md: md.pointee, ms: ms.pointee, storeOperand: immediate, castFromValue: { \(op.castFromValue) }) { %TRAP% }
            """
        }

        for op in atomicRmwOps {
            let opLower = op.op.lowercased()
            let width = op.type == "i32" ? "32" : "64"
            let loadAs = op.type == "i32" ? "UInt32" : "UInt64"
            let cFunc = "wasmkit_atomic_rmw_\(opLower)_\(width)"
            inlineImpls[op.instruction.name] = """
            if let trap = atomicRmw(sp: sp.pointee, md: md.pointee, ms: ms.pointee, rmwOperand: immediate, loadAs: \(loadAs).self, atomicOp: { \(cFunc)($0, $1) }, castFromValue: { \(op.castFromValue) }, castToValue: { \(op.castToValue) }) { %TRAP% }
            """
        }

        for op in atomicRmw8Ops {
            let opLower = op.op.lowercased()
            let cFunc = "wasmkit_atomic_rmw_\(opLower)_8"
            inlineImpls[op.instruction.name] = """
            if let trap = atomicRmw(sp: sp.pointee, md: md.pointee, ms: ms.pointee, rmwOperand: immediate, loadAs: UInt8.self, atomicOp: { \(cFunc)($0, $1) }, castFromValue: { \(op.castFromValue) }, castToValue: { \(op.castToValue) }) { %TRAP% }
            """
        }

        for op in atomicRmw16Ops {
            let opLower = op.op.lowercased()
            let cFunc = "wasmkit_atomic_rmw_\(opLower)_16"
            inlineImpls[op.instruction.name] = """
            if let trap = atomicRmw(sp: sp.pointee, md: md.pointee, ms: ms.pointee, rmwOperand: immediate, loadAs: UInt16.self, atomicOp: { \(cFunc)($0, $1) }, castFromValue: { \(op.castFromValue) }, castToValue: { \(op.castToValue) }) { %TRAP% }
            """
        }

        for op in atomicRmw32Ops {
            let opLower = op.op.lowercased()
            let cFunc = "wasmkit_atomic_rmw_\(opLower)_32"
            inlineImpls[op.instruction.name] = """
            if let trap = atomicRmw(sp: sp.pointee, md: md.pointee, ms: ms.pointee, rmwOperand: immediate, loadAs: UInt32.self, atomicOp: { \(cFunc)($0, $1) }, castFromValue: { \(op.castFromValue) }, castToValue: { \(op.castToValue) }) { %TRAP% }
            """
        }

        inlineImpls["i32AtomicRmwCmpxchg"] = """
        if let trap = atomicCmpxchg(sp: sp.pointee, md: md.pointee, ms: ms.pointee, cmpxchgOperand: immediate, loadAs: UInt32.self, atomicCmpxchg: { ptr, expected, desired in var exp = expected; _ = wasmkit_atomic_cmpxchg_32(ptr, &exp, desired); return exp }, castFromValue: { $0.i32 }, castToValue: { .i32($0) }) { %TRAP% }
        """
        inlineImpls["i64AtomicRmwCmpxchg"] = """
        if let trap = atomicCmpxchg(sp: sp.pointee, md: md.pointee, ms: ms.pointee, cmpxchgOperand: immediate, loadAs: UInt64.self, atomicCmpxchg: { ptr, expected, desired in var exp = expected; _ = wasmkit_atomic_cmpxchg_64(ptr, &exp, desired); return exp }, castFromValue: { $0.i64 }, castToValue: { .i64($0) }) { %TRAP% }
        """
        inlineImpls["i32AtomicRmw8CmpxchgU"] = """
        if let trap = atomicCmpxchg(sp: sp.pointee, md: md.pointee, ms: ms.pointee, cmpxchgOperand: immediate, loadAs: UInt8.self, atomicCmpxchg: { ptr, expected, desired in var exp = expected; _ = wasmkit_atomic_cmpxchg_8(ptr, &exp, desired); return exp }, castFromValue: { UInt8(truncatingIfNeeded: $0.i32) }, castToValue: { .i32(UInt32($0)) }) { %TRAP% }
        """
        inlineImpls["i32AtomicRmw16CmpxchgU"] = """
        if let trap = atomicCmpxchg(sp: sp.pointee, md: md.pointee, ms: ms.pointee, cmpxchgOperand: immediate, loadAs: UInt16.self, atomicCmpxchg: { ptr, expected, desired in var exp = expected; _ = wasmkit_atomic_cmpxchg_16(ptr, &exp, desired); return exp }, castFromValue: { UInt16(truncatingIfNeeded: $0.i32) }, castToValue: { .i32(UInt32($0)) }) { %TRAP% }
        """
        inlineImpls["i64AtomicRmw8CmpxchgU"] = """
        if let trap = atomicCmpxchg(sp: sp.pointee, md: md.pointee, ms: ms.pointee, cmpxchgOperand: immediate, loadAs: UInt8.self, atomicCmpxchg: { ptr, expected, desired in var exp = expected; _ = wasmkit_atomic_cmpxchg_8(ptr, &exp, desired); return exp }, castFromValue: { UInt8(truncatingIfNeeded: $0.i64) }, castToValue: { .i64(UInt64($0)) }) { %TRAP% }
        """
        inlineImpls["i64AtomicRmw16CmpxchgU"] = """
        if let trap = atomicCmpxchg(sp: sp.pointee, md: md.pointee, ms: ms.pointee, cmpxchgOperand: immediate, loadAs: UInt16.self, atomicCmpxchg: { ptr, expected, desired in var exp = expected; _ = wasmkit_atomic_cmpxchg_16(ptr, &exp, desired); return exp }, castFromValue: { UInt16(truncatingIfNeeded: $0.i64) }, castToValue: { .i64(UInt64($0)) }) { %TRAP% }
        """
        inlineImpls["i64AtomicRmw32CmpxchgU"] = """
        if let trap = atomicCmpxchg(sp: sp.pointee, md: md.pointee, ms: ms.pointee, cmpxchgOperand: immediate, loadAs: UInt32.self, atomicCmpxchg: { ptr, expected, desired in var exp = expected; _ = wasmkit_atomic_cmpxchg_32(ptr, &exp, desired); return exp }, castFromValue: { UInt32(truncatingIfNeeded: $0.i64) }, castToValue: { .i64(UInt64($0)) }) { %TRAP% }
        """
        inlineImpls["memoryAtomicWait32"] = """
        try atomicWait32(sp: sp.pointee, md: md.pointee, ms: ms.pointee, waitOperand: immediate)
        """
        inlineImpls["memoryAtomicWait64"] = """
        try atomicWait64(sp: sp.pointee, md: md.pointee, ms: ms.pointee, waitOperand: immediate)
        """
        inlineImpls["memoryAtomicNotify"] = """
        try atomicNotify(sp: sp.pointee, md: md.pointee, ms: ms.pointee, notifyOperand: immediate)
        """
        inlineImpls["atomicFence"] = """
        atomicFence(sp: sp.pointee)
        """

        return inlineImpls
    }

    static func instMethodDecl(_ inst: Instruction) -> String {
        let throwsKwd = inst.mayThrow ? " throws" : ""
        let returnClause: String
        if inst.dispatchesToBranchTarget {
            returnClause = " -> (Pc, CodeSlot)"
        } else if inst.mayUpdatePc {
            returnClause = " -> (Pc, CodeSlot)"
        } else {
            returnClause = ""
        }
        let args = inst.parameters
        return "func \(inst.name)(\(args.map { "\($0.label): \($0.isInout ? "inout " : "")\($0.type)" }.joined(separator: ", ")))\(throwsKwd)\(returnClause)"
    }

    static func generatePrototype(instructions: [Instruction]) -> String {
        var output = """

            extension Execution {
            """
        for inst in instructions {
            output += """

                    mutating \(instMethodDecl(inst)) {
                        fatalError("Unimplemented instruction: \(inst.name)")
                    }
                """
        }
        output += """

            }

            """
        return output
    }

    static func replaceInstMethodSignature(_ inst: Instruction, sourceRoot: URL) throws {
        func tryReplace(file: URL) throws -> Bool {
            let originalContent = try String(contentsOf: file)
            var contents = originalContent
            guard contents.contains("func \(inst.name)(") else {
                return false
            }
            // Replace the found line with the new signature
            var lines = contents.split(separator: "\n", omittingEmptySubsequences: false)
            for (i, line) in lines.enumerated() {
                if let range = line.range(of: "func \(inst.name)(") {
                    lines[i] = lines[i][..<range.lowerBound] + instMethodDecl(inst) + " {"
                    break
                }
            }
            contents = lines.joined(separator: "\n")
            if contents == originalContent {
                return true
            }
            try contents.write(to: file, atomically: true, encoding: .utf8)
            print("Replaced \(inst.name) in \(file.lastPathComponent)")
            return true
        }

        let files = try FileManager.default.contentsOfDirectory(at: sourceRoot.appendingPathComponent("Sources/WasmKit/Execution/Instructions"), includingPropertiesForKeys: nil)
        for file in files {
            guard file.lastPathComponent != "InstructionSupport.swift" else {
                continue
            }
            if try tryReplace(file: file) {
                return
            }
        }
    }
    static func replaceMethodSignature(instructions: [Instruction], sourceRoot: URL) throws {
        for inst in instructions {
            try replaceInstMethodSignature(inst, sourceRoot: sourceRoot)
        }
    }

    static func generateEnumDefinition(instructions: [Instruction]) -> String {
        var output = """
        /// An internal VM instruction.
        ///
        /// NOTE: This enum representation is just for modeling purposes. The actual
        /// runtime representation can be different.
        enum Instruction: Equatable {

        """
        for inst in instructions {
            if let documentation = inst.documentation {
                for line in documentation.split(separator: "\n", omittingEmptySubsequences: false) {
                    output += "    /// \(line)\n"
                }
            }
            output += "    case \(inst.name)"
            if let immediate = inst.immediate {
                output += "("
                if let name = immediate.name {
                    output += name + ": " + immediate.type
                } else {
                    output += immediate.type
                }
                output += ")"
            }
            output += "\n"
        }
        output += "}\n"

        output += generateImmediateDefinitions(instructions: instructions)
        output += "\n"

        output += """
        extension Instruction {
            var rawImmediate: (any InstructionImmediate)? {
                switch self {

        """
        for inst in instructions {
            guard let immediate = inst.immediate else { continue }
            output += "        case .\(inst.name)(let \(immediate.label)): return \(immediate.label)\n"
        }
        output += """
                default: return nil
                }
            }

            /// Emits the immediate operand of this instruction, if any.
            /// Dispatches without existentials so that Embedded Swift, which cannot
            /// call default protocol methods on existentials, can use it.
            func emitImmediate(to emit: (CodeSlot) -> Void) {
                switch self {

        """
        for inst in instructions {
            guard let immediate = inst.immediate else { continue }
            output += "        case .\(inst.name)(let \(immediate.label)): \(immediate.label).emit(to: emit)\n"
        }
        output += """
                default: return
                }
            }
        }

        """

        output += "\n\n"
        output += """
        extension Instruction {
            /// The opcode ID of the instruction.
            var opcodeID: OpcodeID {
                switch self {

        """
        // NOTE: The last instruction is emitted as the `default` arm rather than
        // as a `case`. It is still exhaustive -- both this switch and the enum
        // are generated from `instructions` -- but past ~600 cases the type
        // checker gives up on proving that ("unable to check that this switch is
        // exhaustive in reasonable time"), and a `default` removes that work.
        // Spelling the *last* instruction as the default rather than adding an
        // unreachable one keeps every arm reachable, so no warning either.
        for (i, inst) in instructions.enumerated() {
            if i == instructions.count - 1 {
                output += "        default: return \(i)  // .\(inst.name)\n"
            } else {
                output += "        case .\(inst.name): return \(i)\n"
            }
        }
        output += """
                }
            }
        }

        """

        output += """
        extension Instruction {
            /// Load an instruction from the given program counter.
            /// - Parameter pc: The program counter to read from.
            /// - Returns: The instruction read from the program counter.
            /// - Precondition: The instruction sequence must be compiled with token threading model.
            static func load(from pc: inout Pc) -> Instruction {
                let opcode = pc.read(UInt64.self)
                switch opcode {

        """
        for (i, inst) in instructions.enumerated() {
            if let immediate = inst.immediate {
                let maybeLabel = immediate.name.map { "\($0): " } ?? ""
                output += "        case \(i): return .\(inst.name)(\(maybeLabel)\(immediate.type).load(from: &pc))\n"
            } else {
                output += "        case \(i): return .\(inst.name)\n"
            }
        }
        output += """
                default: fatalError("Unknown instruction opcode: \\(opcode)")
                }
            }
        }

        """
        output += """

        #if EngineStats
        extension Instruction {
            /// The name of the instruction.
            /// - Parameter opcode: The opcode ID of the instruction.
            /// - Returns: The name of the instruction.
            ///
            /// NOTE: This function is used for debugging purposes.
            static func name(opcode: OpcodeID) -> String {
                switch opcode {
        """
        for (i, inst) in instructions.enumerated() {
            output += """

                        case \(i): return "\(inst.name)"
                """
        }
        output += """

                default: fatalError("Unknown instruction index: \\(opcode)")
                }
            }
        }
        #endif // EngineStats

        """
        return output
    }

    static func generateNextInstructionPredictor(instructions: [Instruction]) -> String {
        let controlInstructions = instructions.enumerated().filter { $0.element.isControl }

        var output = """

        #if WasmDebuggingSupport

        /// A protocol for predicting the next instruction(s) that will execute after a control-flow instruction.
        ///
        /// Each `isControl` instruction in VMSpec gets a dedicated method in this protocol.
        /// Adding a new control instruction automatically adds a new protocol requirement,
        /// so any conforming type will fail to compile until it implements the new prediction.
        protocol NextInstructionPredictor: ~Copyable {

        """
        for (_, inst) in controlInstructions {
            output += "    mutating func predictNext_\(inst.name)(operandPc: Pc, sp: Sp) -> [Pc]\n"
        }
        output += """
        }

        extension Instruction {
            /// Dispatches to the appropriate `NextInstructionPredictor` method based on the opcode ID.
            /// - Returns: The predicted next Pc(s), or `nil` if the opcode is not a control instruction.
            static func predictNextPcs(
                opcodeID: OpcodeID, operandPc: Pc, sp: Sp,
                predictor: inout some NextInstructionPredictor & ~Copyable
            ) -> [Pc]? {
                switch opcodeID {

        """
        for (opcode, inst) in controlInstructions {
            output += "        case \(opcode): return predictor.predictNext_\(inst.name)(operandPc: operandPc, sp: sp)\n"
        }
        output += """
                default: return nil
                }
            }

            /// Builds a map from head code slot to opcode ID for all control-flow instructions.
            ///
            /// This is generated so that adding a new `isControl` instruction automatically
            /// includes it in the map without manual updates.
            static func buildControlHeadSlotMap(
                threadingModel: EngineConfiguration.ThreadingModel
            ) -> [CodeSlot: OpcodeID] {
                var map = [CodeSlot: OpcodeID]()

        """
        for (_, inst) in controlInstructions {
            let dummyExpr: String
            if let layout = inst.immediateLayout {
                let fields = layout.fields.map { field in
                    "\(field.name): \(field.type.zeroLiteral)"
                }.joined(separator: ", ")
                dummyExpr = ".\(inst.name)(.init(\(fields)))"
            } else if let immediate = inst.immediate {
                // Simple immediate type (e.g. `BrOperand`, `OnEnterOperand`).
                // `.zero` rather than `(0)`: the wrapper types (`BrOffset`) take
                // no integer literal, and the plain integers have it too.
                dummyExpr = ".\(inst.name)(\(immediate.type).zero)"
            } else {
                dummyExpr = ".\(inst.name)"
            }
            output += """
                        do {
                            let inst = Instruction\(dummyExpr)
                            map[inst.headSlot(threadingModel: threadingModel)] = inst.opcodeID
                        }

            """
        }
        output += """
                    return map
                }
            }

            #endif // WasmDebuggingSupport

            """
        return output
    }

    static func generateImmediateDefinitions(instructions: [Instruction]) -> String {
        var output = ""

        output += """

        extension Instruction {
            // MARK: - Instruction Immediates

        """

        var emittedImmediateTypes = Set<String>()
        for inst in instructions {
            guard let layout = inst.immediateLayout else { continue }
            guard emittedImmediateTypes.insert(layout.name).inserted else { continue }

            let definition = layout.buildDeclaration()
            output += "\n"
            for line in definition.split(separator: "\n") {
                output += "    " + line + "\n"
            }
        }

        output += "}\n"

        return output
    }

    static func generateDirectThreadedCode(instructions: [Instruction], inlineImpls: [String: String]) -> String {
        var output = """
            extension Execution {
            """
        for inst in instructions {
            let args = inst.parameters.map { label, _, isInout in
                let isExecParam = ExecutionParameter.allCases.contains { $0.label == label }
                if isExecParam {
                    return "\(label): \(isInout ? "&" : "")\(label).pointee"
                } else {
                    return "\(label): \(isInout ? "&" : "")\(label)"
                }
            }.joined(separator: ", ")
            let throwsKwd = inst.mayThrow ? " throws" : ""
            let tryKwd = inst.mayThrow ? "try " : ""
            output += """

                @_silgen_name("wasmkit_execute_\(inst.name)") @inline(__always)
                mutating func execute_\(inst.name)(\(wrapperParameters(of: inst).map { "\($0.label): UnsafeMutablePointer<\($0.type)>" }.joined(separator: ", ")))\(throwsKwd) -> CodeSlot {

            """
            if let immediate = inst.immediate {
                let loader = inst.usesWordImmediateLoad ? "loadWords" : "load"
                output += """
                        let \(immediate.label) = \(immediate.type).\(loader)(from: &pc.pointee)

                """
            }
            let call = "\(tryKwd)self.\(inst.name)(\(args))"
            if inst.dispatchesToBranchTarget {
                // The body hands back the head slot of the instruction to run
                // next -- for a conditional branch that is `pc` itself on the
                // fall-through arm -- and the single dispatch load lives here,
                // out of the branch. See `Instruction.dispatchesToBranchTarget`.
                output += """
                        let (target, next) = \(call)
                        pc.pointee = target.advanced(by: 1)
                        return next
                    }

                """
                continue
            }
            if inst.mayUpdatePc {
                output += """
                        let next: CodeSlot
                        (pc.pointee, next) = \(call)

                """
            } else if inst.mayDispatchToTrap {
                // Read the next head slot and bump `pc` up front: the body has a second
                // exit (a trap pseudo-instruction's head slot) and tail-merging the two
                // exits would cost the fast path an extra address computation plus a
                // branch to reach the shared load. See `Instruction.mayDispatchToTrap`.
                let impl = (inlineImpls[inst.name] ?? call)
                    .replacingOccurrences(of: "%TRAP%", with: "return trap.directThreadedHeadSlot")
                output += """
                        let next = pc.pointee.pointee
                        pc.pointee = pc.pointee.advanced(by: 1)
                        \(impl)

                """
            } else if inst.readsNextHandlerUpFront {
                // Read the next head slot right after the immediate and bump `pc` up
                // front, so that the two 64-bit loads are adjacent: LLVM folds them and
                // the `pc` advance into one `ldp x8, x4, [x1], #0x10`. Placed after the
                // body instead, the next-handler load cannot be hoisted over the
                // handler's result store (it may alias, as far as the optimizer knows)
                // and stays a separate `ldr` + `add`. See
                // `ImmediateLayout.buildDeclaration()` for the matching one-word
                // immediate read.
                output += """
                        let next = pc.pointee.pointee
                        pc.pointee = pc.pointee.advanced(by: 1)
                        \(inlineImpls[inst.name] ?? call)

                """
            } else {
                output += """
                        \(inlineImpls[inst.name] ?? call)
                        let next = pc.pointee.pointee
                        pc.pointee = pc.pointee.advanced(by: 1)

                """
            }
            output += """
                    return next
                }
            """
        }
        output += """

            }

            """
        return output
    }

    /// Emits the token-threaded wrapper of every handler that can dispatch to a trap
    /// pseudo-instruction.
    ///
    /// The direct-threaded wrapper returns the trap handler's address so that the C
    /// trampoline tail-calls it; token threading has no handler addresses, so it raises
    /// the trap from the dispatcher instead. The handler body itself is written once and
    /// inlined into both.
    static func generateTokenThreadedTrapWrappers(instructions: [Instruction], inlineImpls: [String: String]) -> String {
        let wrapped = instructions.filter { $0.mayDispatchToTrap }
        guard !wrapped.isEmpty else { return "" }
        var output = """
            extension Execution {
            """
        for inst in wrapped {
            let args = inst.parameters.map { label, _, isInout in
                let isExecParam = ExecutionParameter.allCases.contains { $0.label == label }
                if isExecParam {
                    return "\(label): \(isInout ? "&" : "")\(label).pointee"
                } else {
                    return "\(label): \(isInout ? "&" : "")\(label)"
                }
            }.joined(separator: ", ")
            let call = "self.\(inst.name)(\(args))"
            let impl = (inlineImpls[inst.name] ?? call)
                .replacingOccurrences(of: "%TRAP%", with: "try trap.raise()")
            output += """

                @inline(__always)
                mutating func executeToken_\(inst.name)(\(wrapperParameters(of: inst).map { "\($0.label): UnsafeMutablePointer<\($0.type)>" }.joined(separator: ", "))) throws -> CodeSlot {

            """
            if let immediate = inst.immediate {
                output += """
                        let \(immediate.label) = \(immediate.type).load(from: &pc.pointee)

                """
            }
            output += """
                    \(impl)
                    let next = pc.pointee.pointee
                    pc.pointee = pc.pointee.advanced(by: 1)
                    return next
                }
            """
        }
        output += """

            }

            """
        return output
    }

    /// Emits a constant-foldable head-slot accessor for each trap pseudo-instruction.
    static func generateTrapPseudoInstructionSlots(instructions: [Instruction]) -> String {
        var output = """

            extension Instruction {

            """
        for (opcode, inst) in instructions.enumerated() where inst.isTrapPseudoInstruction {
            output += """
                    /// The direct-threaded head slot of the `\(inst.name)` pseudo-instruction.
                    ///
                    /// Reads one element of the handler table directly: going through
                    /// `handler` would copy the whole table into a stack temporary and
                    /// leave the reading handler with a stack-protector prologue.
                    @inline(__always)
                    static var \(inst.name)HeadSlot: CodeSlot {
                        #if os(WASI) || $Embedded
                        fatalError("Direct threading is not supported on this platform")
                        #else
                        return CodeSlot(wasmkit_tc_exec_handlers.\(opcode))
                        #endif
                    }

            """
        }
        output += """
            }

            """
        return output
    }

    static func generateDirectThreadedCodeOfCPart(instructions: [Instruction]) -> String {
        var output = ""

        func handlerName(_ inst: Instruction) -> String {
            "wasmkit_tc_\(inst.name)"
        }

        // Instructions that declare the same `handlerIdentity` compile to bit-identical
        // handler bodies, so emit the trampoline once and let every opcode in the group
        // point its handler-table entry at it. Leaving the duplicates in makes the
        // compiler's function merging pass fold them and replace each duplicate with a
        // `b <canonical>` thunk, which the table then points at: one extra taken branch
        // on every dispatch to that opcode. The token-threaded dispatcher is generated
        // from the same mapping, so both models run the same body for an alias.
        let owners = canonicalHandlerOwners(instructions: instructions)
        let emittedHandlers = instructions.filter { owners[$0.name]!.name == $0.name }

        for inst in emittedHandlers {
            let abiParams = ExecutionParameter.allCases
            let bodyParams = wrapperParameters(of: inst)
            output += """
            SWIFT_CC(swiftasync) static inline void \(handlerName(inst))(\(abiParams.map { "\($0.cType) \($0.label)" }.joined(separator: ", ")), SWIFT_CONTEXT void *state) {
                SWIFT_CC(swift) uint64_t wasmkit_execute_\(inst.name)(\(bodyParams.map { "\($0.cType) *\($0.label)" }.joined(separator: ", ")), SWIFT_CONTEXT void *state, SWIFT_ERROR_RESULT void **error);
                void * _Nullable error = NULL; uint64_t next;
                INLINE_CALL next = wasmkit_execute_\(inst.name)(\(bodyParams.map { "&\($0.label)" }.joined(separator: ", ")), state, &error);\n
            """
            if inst.mayThrow {
                output += "    if (error) return wasmkit_execution_state_set_error(error, sp, state);\n"
            }
            // The accumulators are dead everywhere except between a producer and the
            // consumer immediately after it, so a handler with a real `bl` in it hands
            // on indeterminate values rather than spilling `x4`/`d0` around its call.
            // See `Instruction.forwardsAccumulator` and `WASMKIT_DEAD_ACCUMULATORS`.
            let accArgs: String
            if inst.forwardsAccumulator {
                accArgs = "ireg, freg"
            } else {
                accArgs = "dead_ireg, dead_freg"
                output += "    WASMKIT_DEAD_ACCUMULATORS(dead_ireg, dead_freg);\n"
            }
            output += """
                return ((wasmkit_tc_exec)next)(sp, pc, md, ms, \(accArgs), state);
            }

            """
        }

        output += """
        // Indexed by opcode ID. Opcodes whose handlers are bit-identical (see
        // `Instruction.handlerIdentity` in VMSpec) share a single entry point here,
        // so that dispatch never goes through a compiler-generated merge thunk.
        static const uintptr_t wasmkit_tc_exec_handlers[] = {

        """
        for inst in instructions {
            output += "    (uintptr_t)((wasmkit_tc_exec)&\(handlerName(owners[inst.name]!))),\n"
        }
        output += """
        };

        """

        return output
    }

    static func main(arguments: [String]) throws {
        let sourceRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

        if arguments.count > 1 {
            switch arguments[1] {
            case "prototype":
                print(generatePrototype(instructions: instructions))
                return
            case "replace":
                try replaceMethodSignature(instructions: instructions, sourceRoot: sourceRoot)
            default: break
            }
        }

        let header = """
            // swift-format-ignore-file
            //// Automatically generated by Utilities/Sources/VMGen.swift
            //// DO NOT EDIT DIRECTLY


            """

        let projectSources = ["Sources"]

        let inlineImpls = generateBasicInstImplementations()

        let generatedFiles = [
            GeneratedFile(
                projectSources + ["WasmKit", "Execution", "DispatchInstruction.swift"],
                header
                + """
                // Include the C inline code to codegen together with the Swift code.
                import _CWasmKit.InlineCode

                // MARK: - Token Threaded Code

                """
                + generateDispatcher(instructions: instructions)
                + """


                """
                + generateTokenThreadedTrapWrappers(instructions: instructions, inlineImpls: inlineImpls)
                + """

                // MARK: - Direct Threaded Code

                """
                + generateDirectThreadedCode(instructions: instructions, inlineImpls: inlineImpls)
                + """

                #if !(os(WASI) || $Embedded)
                /// An addressable copy of the direct-threading handler table.
                ///
                /// `wasmkit_tc_exec_handlers` is a C `static const` array, which Swift
                /// imports as a tuple **value**: `withUnsafePointer(to:)` on it has to
                /// materialise the whole table, and it does so not with a memcpy from a
                /// constant but with an unrolled `adrp`/`add`/`stp` run that re-creates
                /// every entry, behind a `___chkstk_darwin` probe once the frame passes
                /// 4 KB. `Instruction.handler` runs once per *emitted instruction*, so
                /// paying that per call made it the single most expensive symbol in
                /// eager translation. Copy the table once per process instead.
                ///
                /// The copy has to live on the Swift side. Handing Swift a pointer from
                /// C -- either a `static inline` accessor or a `static const uintptr_t *`
                /// next to the table -- also removes the copy, but referencing either one
                /// from Swift stops the Swift `execute_*` bodies inlining into the
                /// `wasmkit_tc_*` trampolines of the same header and doubles the cost of
                /// every dispatch (9609 -> 18578 handler instructions). That is the
                /// hazard `_CWasmKit.h` records for `wasmkit_tc_start`.
                /// See `.track/issues/036-startup-cost.md`.
                nonisolated(unsafe) private let wasmkitExecHandlerTable: UnsafePointer<UInt> = {
                    let count = MemoryLayout.size(ofValue: wasmkit_tc_exec_handlers) / MemoryLayout<wasmkit_tc_exec>.size
                    let table = UnsafeMutablePointer<UInt>.allocate(capacity: count)
                    withUnsafePointer(to: wasmkit_tc_exec_handlers) {
                        $0.withMemoryRebound(to: UInt.self, capacity: count) {
                            table.update(from: $0, count: count)
                        }
                    }
                    // Deliberately never deallocated: one table for the process lifetime.
                    return UnsafePointer(table)
                }()
                #endif

                extension Instruction {
                    /// The tail-calling execution handler for the instruction.
                    var handler: UInt {
                        #if os(WASI) || $Embedded
                        fatalError("Direct threading is not supported on this platform")
                        #else
                        return wasmkitExecHandlerTable[Int(self.opcodeID)]
                        #endif
                    }
                }

                """
                + generateTrapPseudoInstructionSlots(instructions: instructions)
            ),
            GeneratedFile(
                projectSources + ["_CWasmKit", "include", "DirectThreadedCode.inc"],
                header + generateDirectThreadedCodeOfCPart(instructions: instructions)
            ),
            GeneratedFile(
                projectSources + ["WasmKit", "Execution", "Instructions", "Instruction.swift"],
                header + generateEnumDefinition(instructions: instructions)
                + generateNextInstructionPredictor(instructions: instructions)
            ),
        ]

        for file in generatedFiles {
            try file.writeIfChanged(sourceRoot: sourceRoot)
        }

        try replaceMethodSignature(instructions: instructions, sourceRoot: sourceRoot)
    }
}
