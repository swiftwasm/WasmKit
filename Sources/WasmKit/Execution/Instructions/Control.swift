/// > Note:
/// <https://webassembly.github.io/spec/core/exec/instructions.html#control-instructions>
extension Execution {
    func unreachable(sp: Sp, pc: Pc) throws -> (Pc, CodeSlot) {
        throw Trap(.unreachable)
    }
    mutating func nop(sp: Sp) {
    }

    mutating func br(sp: Sp, pc: Pc, immediate: Instruction.BrOperand) -> (Pc, CodeSlot) {
        return pc.advanced(by: Int(immediate)).next()
    }
    mutating func brIf(sp: Sp, pc: Pc, immediate: Instruction.BrIfOperand) -> (Pc, CodeSlot) {
        // NOTE: Marked as `_fastPath` to teach the compiler not to use conditional
        // instructions (e.g. csel) to utilize the branch prediction. Typically
        // if-conversion is applied to optimize branches into conditional instructions
        // but it's not always the best choice for performance when the branch is
        // highly predictable:
        //
        // > Use branches when the condition is highly predictable. The cost of
        // > mispredicts will be low, and the code will be executed with optimal
        // > latency.
        // >
        // > Apple Silicon CPU Optimization Guide: 3.0 (Page 105)
        //
        // We prefer branch instructions over conditional instructions to provide
        // the best performance when guest code is highly predictable.
        guard _fastPath(sp[i32: immediate.condition] != 0) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    mutating func brIfNot(sp: Sp, pc: Pc, immediate: Instruction.BrIfOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for the rationale.
        guard _fastPath(sp[i32: immediate.condition] == 0) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Inlined into its handler, which otherwise calls it out of line with a
    /// stack frame. The clamp is a data select, not a branch to predict.
    @inline(__always)
    mutating func brTable(sp: Sp, pc: Pc, immediate: Instruction.BrTableOperand) -> (Pc, CodeSlot) {
        let index = sp[i32: immediate.index]
        let normalizedOffset = min(Int(index), Int(immediate.lastIndex))
        let entry = immediate.baseAddress[normalizedOffset]
        return pc.advanced(by: Int(entry.offset)).next()
    }

    /// Returns to the caller.
    ///
    /// This handler covers only the case where the caller runs in the same
    /// instance as the frame being popped, which is every return inside a module
    /// and therefore almost every return. `md`/`ms` still describe the right
    /// memory, so the whole instruction is: load the two saved slots, check the
    /// flag the call recorded in the saved PC, dispatch.
    ///
    /// The cross-instance case is handed off to ``returnCrossInstance`` instead of
    /// being handled here, so that this handler contains no call at all. A single
    /// call instruction anywhere in it (`bl` on arm64, `call` on x86-64) -- and
    /// switching `md`/`ms` needs one, for `wasmkit_trap_guard_set_current_memory`
    /// -- would cost a stack frame's worth of prologue and epilogue on *every*
    /// return. As it stands the handler is 6 instructions on arm64 and 8 on
    /// x86-64, with no frame, ending in an indirect branch to the next handler.
    @inline(__always)
    mutating func _return(sp: inout Sp, pc: Pc, md: inout Md, ms: inout Ms) -> (Pc, CodeSlot) {
        let oldSp = sp
        let rawReturnPC = oldSp.rawReturnPC
        guard _fastPath(rawReturnPC & Sp.returnPCNeedsMemoryRestore == 0) else {
            // Re-dispatch with `sp`/`pc` untouched; `returnCrossInstance` pops.
            // The slot is read through the engine: loads only, no call.
            return (pc, store.value.engine.crossInstanceReturnSlot)
        }
        sp = oldSp.previousSP.unsafelyUnwrapped
        // The flag bit is clear, so the slot is the return `Pc` as it stands.
        let pc = Pc(bitPattern: UInt(rawReturnPC)).unsafelyUnwrapped
        return pc.next()
    }

    @inline(__always)
    mutating func i64XorShiftReturn(sp: inout Sp, pc: Pc, md: inout Md, ms: inout Ms, immediate: Instruction.I64XorShiftReturnOperand) -> (Pc, CodeSlot) {
        let input = sp[i64: immediate.input]
        let result = input ^ (input &>> immediate.shift)
        sp[i64: immediate.result] = result
        sp[immediate.dest] = sp[immediate.result]
        return _return(sp: &sp, pc: pc, md: &md, ms: &ms)
    }

    @inline(__always)
    mutating func returnCopy(sp: inout Sp, pc: Pc, md: inout Md, ms: inout Ms, immediate: Instruction.CopyStackOperand) -> (Pc, CodeSlot) {
        sp[immediate.dest] = sp[immediate.source]
        return _return(sp: &sp, pc: pc, md: &md, ms: &ms)
    }

    @inline(__always)
    mutating func returnCopy2(sp: inout Sp, pc: Pc, md: inout Md, ms: inout Ms, immediate: Instruction.CopyStack2Operand) -> (Pc, CodeSlot) {
        let value0 = sp[immediate.source0]
        let value1 = sp[immediate.source1]
        sp[immediate.dest0] = value0
        sp[immediate.dest1] = value1
        return _return(sp: &sp, pc: pc, md: &md, ms: &ms)
    }

    /// Returns to a caller in a different instance, switching `md`/`ms` back.
    ///
    /// Never emitted by the translator: ``_return`` dispatches here when the frame
    /// it is about to pop was entered across an instance boundary, so `sp` and `pc`
    /// are still exactly what that `_return` was given.
    @inline(__always)
    mutating func returnCrossInstance(sp: inout Sp, pc: Pc, md: inout Md, ms: inout Ms) -> (Pc, CodeSlot) {
        var pc = pc
        popFrameRestoringCurrentMemory(sp: &sp, pc: &pc, md: &md, ms: &ms)
        return pc.next()
    }

    mutating func endOfExecution(sp: inout Sp, pc: Pc) throws -> (Pc, CodeSlot) {
        throw EndOfExecution(sp: sp)
    }

    @inline(__always)
    mutating func call(sp: inout Sp, pc: Pc, md: inout Md, ms: inout Ms, immediate: Instruction.CallOperand) throws -> (Pc, CodeSlot) {
        var pc = pc

        (pc, sp) = try invoke(
            function: immediate.callee,
            callerInstance: currentInstance(sp: sp),
            arguments: immediate.arguments, spAddend: immediate.spAddend,
            sp: sp, pc: pc, md: &md, ms: &ms
        )
        return pc.next()
    }

    @inline(__always)
    private mutating func _internalCall(
        sp: inout Sp,
        pc: inout Pc,
        callee: InternalFunction,
        internalCallOperand: Instruction.CallOperand
    ) throws {
        // The callee is known to be a function defined within the same module, so we can
        // skip updating the current instance -- and, by recording that in the frame,
        // the matching `_return` can skip checking for it too.
        let (iseq, instance) = internalCallOperand.callee.assumeCompiled()
        sp = try pushFrame(
            iseq: iseq,
            function: instance,
            sp: sp, newSp: sp.advanced(by: internalCallOperand.spAddend), returnPC: pc,
            needsMemoryRestoreOnReturn: false
        )
        pc = iseq.baseAddress
    }

    @inline(__always)
    mutating func internalCall(sp: inout Sp, pc: Pc, immediate: Instruction.CallOperand) -> (Pc, CodeSlot) {
        let (iseq, function) = immediate.callee.assumeCompiled()
        let newSp = sp.advanced(by: immediate.spAddend)
        guard pushSmallFrame(iseq: iseq, function: function, sp: sp, newSp: newSp, returnPC: pc) else {
            // Revisit the same two-slot operand with the slow handler. No guest
            // state changed, including the caller frame used for trap backtraces.
            return (pc.advanced(by: -2), store.value.engine.internalCallSlowSlot)
        }
        sp = newSp
        return iseq.baseAddress.next()
    }

    /// Enters the function whose code `rawCallee` is the address of.
    @inline(__always)
    mutating func directCall(sp: inout Sp, pc: Pc, immediate: Instruction.CallOperand) -> (Pc, CodeSlot) {
        let entry = Pc(bitPattern: UInt(immediate.rawCallee)).unsafelyUnwrapped
        let newSp = sp.advanced(by: immediate.spAddend)
        guard pushDirectFrame(entry: entry, sp: sp, newSp: newSp, returnPC: pc) else {
            // Revisit the same two-slot operand with the slow handler. No guest
            // state changed, including the caller frame used for trap backtraces.
            return (pc.advanced(by: -2), store.value.engine.directCallSlowSlot)
        }
        sp = newSp
        return entry.next()
    }

    @inline(__always)
    mutating func directCallSlow(sp: inout Sp, pc: Pc, immediate: Instruction.CallOperand) throws -> (Pc, CodeSlot) {
        var pc = pc
        // Through the function, which has its code as it is now.
        let entry = Pc(bitPattern: UInt(immediate.rawCallee)).unsafelyUnwrapped
        let call = Instruction.CallOperand(
            rawCallee: CallHeader(entry: entry).rawFunction, arguments: immediate.arguments, spAddend: immediate.spAddend)
        try _internalCall(sp: &sp, pc: &pc, callee: call.callee, internalCallOperand: call)
        return pc.next()
    }

    @inline(__always)
    mutating func directCopyCall(sp: inout Sp, pc: Pc, immediate: Instruction.CopyCallOperand) -> (Pc, CodeSlot) {
        sp[immediate.dest] = sp[immediate.source]
        let call = Instruction.CallOperand(rawCallee: immediate.rawCallee, arguments: immediate.arguments, spAddend: immediate.spAddend)
        // The final two slots have the layout of a call operand, so a failed
        // fast path is revisited without repeating the copy.
        return directCall(sp: &sp, pc: pc, immediate: call)
    }

    @inline(__always)
    mutating func directCopy2Call(sp: inout Sp, pc: Pc, immediate: Instruction.Copy2CallOperand) -> (Pc, CodeSlot) {
        let value0 = sp[immediate.source0]
        let value1 = sp[immediate.source1]
        sp[immediate.dest0] = value0
        sp[immediate.dest1] = value1
        let call = Instruction.CallOperand(rawCallee: immediate.rawCallee, arguments: immediate.arguments, spAddend: immediate.spAddend)
        return directCall(sp: &sp, pc: pc, immediate: call)
    }

    /// Writes `instruction` over the instruction at `head`, which has the same layout.
    @inline(__always)
    private func relink(_ head: Pc, to instruction: Instruction, threadingModel: EngineConfiguration.ThreadingModel) {
        var slot = head + 1
        instruction.emitImmediate {
            slot.pointee = $0
            slot += 1
        }
        head.pointee = instruction.headSlotInline(threadingModel: threadingModel)
    }

    @inline(__always)
    mutating func internalCallSlow(sp: inout Sp, pc: Pc, immediate: Instruction.CallOperand) throws -> (Pc, CodeSlot) {
        var pc = pc
        let callee = immediate.callee
        try _internalCall(sp: &sp, pc: &pc, callee: callee, internalCallOperand: immediate)
        return pc.next()
    }

    @inline(__always)
    mutating func compilingCall(sp: inout Sp, pc: Pc, immediate: Instruction.CallOperand) throws -> (Pc, CodeSlot) {
        var pc = pc
        // NOTE: `CompilingCallOperand` consumes 2 slots, discriminator is at -3
        let headSlotPc = pc.advanced(by: -3)
        let callee = immediate.callee
        let iseq = try callee.wasm.ensureCompiled(store: store)
        #if os(Linux) && arch(x86_64) && !hasFeature(Embedded)
            CContinuationCall.completePending(in: store.value, handler: headSlotPc, call: immediate, callee: iseq)
        #endif
        let configuration = store.value.engine.configuration
        if configuration.threadingModel == .direct, configuration.nativeRegions, !callee.wasm.instance.isDebuggable,
            let height = NativeRegionCatalog.maskedUpdateStackHeight(callee: callee, iseq: iseq, store: store),
            let limit = UInt16(exactly: Int(immediate.spAddend.value) + height * MemoryLayout<StackSlot>.stride)
        {
            let linked = Instruction.nativeI32MaskedUpdateSlotCall(
                .init(rawCallee: immediate.rawCallee, arguments: immediate.arguments, stackLimit: limit, spAddend: immediate.spAddend))
            var slot = headSlotPc + 1
            linked.emitImmediate {
                slot.pointee = $0
                slot += 1
            }
            headSlotPc.pointee = linked.headSlotInline(threadingModel: .direct)
        } else if let entry = callee.directCallEntry(iseq: iseq) {
            var linked = immediate
            linked.rawCallee = UInt64(UInt(bitPattern: entry))
            relink(headSlotPc, to: .directCall(linked), threadingModel: configuration.threadingModel)
        } else {
            // Avoid redispatch through the small-frame handler for large frames.
            let replaced: Instruction = iseq.hasSmallFrameInit ? .internalCall(immediate) : .internalCallSlow(immediate)
            headSlotPc.pointee = replaced.headSlotInline(threadingModel: configuration.threadingModel)
        }
        try _internalCall(sp: &sp, pc: &pc, callee: callee, internalCallOperand: immediate)
        return pc.next()
    }

    @inline(__always)
    mutating func compilingCopyCall(sp: inout Sp, pc: Pc, immediate: Instruction.CopyCallOperand) throws -> (Pc, CodeSlot) {
        sp[immediate.dest] = sp[immediate.source]
        let call = Instruction.CallOperand(rawCallee: immediate.rawCallee, arguments: immediate.arguments, spAddend: immediate.spAddend)
        let iseq = try call.callee.wasm.ensureCompiled(store: store)
        let threadingModel = store.value.engine.configuration.threadingModel
        if threadingModel == .direct, store.value.engine.configuration.nativeRegions,
            immediate.dest == LVReg(immediate.arguments),
            let height = NativeRegionCatalog.maskedUpdateStackHeight(callee: call.callee, iseq: iseq, store: store),
            let limit = Int32(exactly: Int(immediate.spAddend.value) + height * MemoryLayout<StackSlot>.stride)
        {
            // The native handler recovers the original destination from
            // arguments, so the first operand can hold the combined bound.
            var specialized = immediate
            specialized.dest = LVReg(storage: limit)
            let head = pc - 4
            var slot = head + 1
            Instruction.nativeI32MaskedUpdateCall(specialized).emitImmediate {
                slot.pointee = $0
                slot += 1
            }
            head.pointee = Instruction.nativeI32MaskedUpdateCall(specialized).headSlotInline(threadingModel: .direct)
        } else if let entry = call.callee.directCallEntry(iseq: iseq) {
            var linked = immediate
            linked.rawCallee = UInt64(UInt(bitPattern: entry))
            relink(pc - 4, to: .directCopyCall(linked), threadingModel: threadingModel)
        } else {
            // `internalCopyCall` enters through `internalCall`'s fast path,
            // which only takes a small frame.
            let replaced: Instruction =
                iseq.hasSmallFrameInit ? .internalCopyCall(immediate) : .internalCopyCallSlow(immediate)
            pc.advanced(by: -4).pointee = replaced.headSlotInline(threadingModel: threadingModel)
        }
        return try internalCallSlow(sp: &sp, pc: pc, immediate: call)
    }

    @inline(__always)
    mutating func internalCopyCallSlow(sp: inout Sp, pc: Pc, immediate: Instruction.CopyCallOperand) throws -> (Pc, CodeSlot) {
        sp[immediate.dest] = sp[immediate.source]
        let call = Instruction.CallOperand(rawCallee: immediate.rawCallee, arguments: immediate.arguments, spAddend: immediate.spAddend)
        return try internalCallSlow(sp: &sp, pc: pc, immediate: call)
    }

    @inline(__always)
    mutating func internalCopyCall(sp: inout Sp, pc: Pc, immediate: Instruction.CopyCallOperand) -> (Pc, CodeSlot) {
        sp[immediate.dest] = sp[immediate.source]
        let call = Instruction.CallOperand(rawCallee: immediate.rawCallee, arguments: immediate.arguments, spAddend: immediate.spAddend)
        // The final two slots retain the ordinary call operand layout, so
        // internalCall can redispatch a failed fast path without repeating copies.
        return internalCall(sp: &sp, pc: pc, immediate: call)
    }

    @inline(__always)
    mutating func compilingCopy2Call(sp: inout Sp, pc: Pc, immediate: Instruction.Copy2CallOperand) throws -> (Pc, CodeSlot) {
        let value0 = sp[immediate.source0]
        let value1 = sp[immediate.source1]
        sp[immediate.dest0] = value0
        sp[immediate.dest1] = value1
        let call = Instruction.CallOperand(rawCallee: immediate.rawCallee, arguments: immediate.arguments, spAddend: immediate.spAddend)
        let iseq = try call.callee.wasm.ensureCompiled(store: store)
        let engine = store.value.engine
        let firstArgument = immediate.arguments
        let secondArgument = firstArgument + VReg(slotIndex: 1)
        // Copies emitted while popping arguments may be in reverse order.
        let inOrder = immediate.dest0 == firstArgument && immediate.dest1 == secondArgument
        let reversed = immediate.dest1 == firstArgument && immediate.dest0 == secondArgument
        if engine.configuration.threadingModel == .direct, engine.configuration.nativeRegions,
            inOrder || reversed,
            let limit = Int16(exactly: Int(immediate.spAddend.value) + iseq.maxStackHeight * MemoryLayout<StackSlot>.stride)
        {
            let signature = engine.resolveType(call.callee.type)
            if signature.parameters == [.i64, .i64], signature.results == [.i64],
                NativeRegionCatalog.matchesI64SubLeaf(iseq)
            {
                // The first destination is the result slot, so reuse its
                // immediate field for the original callee's stack bound.
                var linked = immediate
                linked.source0 = inOrder ? immediate.source0 : immediate.source1
                linked.source1 = inOrder ? immediate.source1 : immediate.source0
                linked.dest0 = VReg(byteOffset: limit)
                linked.dest1 = secondArgument
                var slot = pc - 3
                Instruction.nativeI64SubCall(linked).emitImmediate {
                    slot.pointee = $0
                    slot += 1
                }
                (pc - 4).pointee = Instruction.nativeI64SubCall(linked).headSlotInline(threadingModel: .direct)
                return try internalCallSlow(sp: &sp, pc: pc, immediate: call)
            }
        }
        if let entry = call.callee.directCallEntry(iseq: iseq) {
            var linked = immediate
            linked.rawCallee = UInt64(UInt(bitPattern: entry))
            relink(pc - 4, to: .directCopy2Call(linked), threadingModel: engine.configuration.threadingModel)
            return try internalCallSlow(sp: &sp, pc: pc, immediate: call)
        }
        // `internalCopy2Call` enters through `internalCall`'s fast path, which only
        // takes a small frame.
        let replaced: Instruction =
            iseq.hasSmallFrameInit ? .internalCopy2Call(immediate) : .internalCopy2CallSlow(immediate)
        pc.advanced(by: -4).pointee = replaced.headSlotInline(
            threadingModel: store.value.engine.configuration.threadingModel)
        return try internalCallSlow(sp: &sp, pc: pc, immediate: call)
    }

    @inline(__always)
    mutating func internalCopy2CallSlow(sp: inout Sp, pc: Pc, immediate: Instruction.Copy2CallOperand) throws -> (Pc, CodeSlot) {
        let value0 = sp[immediate.source0]
        let value1 = sp[immediate.source1]
        sp[immediate.dest0] = value0
        sp[immediate.dest1] = value1
        let call = Instruction.CallOperand(rawCallee: immediate.rawCallee, arguments: immediate.arguments, spAddend: immediate.spAddend)
        return try internalCallSlow(sp: &sp, pc: pc, immediate: call)
    }

    @inline(__always)
    mutating func internalCopy2Call(sp: inout Sp, pc: Pc, immediate: Instruction.Copy2CallOperand) -> (Pc, CodeSlot) {
        let value0 = sp[immediate.source0]
        let value1 = sp[immediate.source1]
        sp[immediate.dest0] = value0
        sp[immediate.dest1] = value1
        let call = Instruction.CallOperand(rawCallee: immediate.rawCallee, arguments: immediate.arguments, spAddend: immediate.spAddend)
        // The final two slots retain the ordinary call operand layout, so
        // internalCall can redispatch a failed fast path without repeating copies.
        return internalCall(sp: &sp, pc: pc, immediate: call)
    }

    @inline(never)
    private func prepareForIndirectCall(
        sp: Sp, tableIndex: TableIndex, expectedType: InternedFuncType,
        address: VReg
    ) throws -> (InternalFunction, InternalInstance) {
        let callerInstance = currentInstance(sp: sp)
        let table = callerInstance.tables[Int(tableIndex)]
        let value = sp[address].asAddressOffset(table.limits.isMemory64)
        // A table64 index beyond `Int` is out of bounds for any table; converting
        // it before the check below would trap the host instead.
        guard let elementIndex = Int(exactly: value), elementIndex < table.elementCount else {
            throw Trap(.tableOutOfBounds(Int(clamping: value)))
        }
        // A slot holds the bare address; `0` is the null reference.
        let rawBitPattern = table.rawElement(at: elementIndex)
        guard rawBitPattern != 0 else {
            throw Trap(.indirectCallToNull(elementIndex))
        }
        let function = InternalFunction(bitPattern: rawBitPattern)
        guard function.type == expectedType else {
            throw Trap(
                .typeMismatchCall(
                    actual: store.value.engine.resolveType(function.type),
                    expected: store.value.engine.resolveType(expectedType)
                ))
        }
        return (function, callerInstance)
    }

    @inline(__always)
    mutating func callIndirect(sp: inout Sp, pc: Pc, md: inout Md, ms: inout Ms, immediate: Instruction.CallIndirectOperand) throws -> (Pc, CodeSlot) {
        var pc = pc
        let (function, callerInstance) = try prepareForIndirectCall(
            sp: sp, tableIndex: immediate.tableIndex, expectedType: immediate.type,
            address: immediate.index
        )
        // Most indirect calls go to an already compiled function of the same
        // instance. Enter it the way `internalCall` does, without `invoke`'s
        // compilation check and instance switch.
        if function.isWasm {
            let callee = function.wasm
            // A callee that a direct call was linked to before is entered the same
            // way: what the call needs is in the header of the code it jumps to.
            if callee.instance == callerInstance, let entry = callee.directEntry {
                let newSp = sp.advanced(by: immediate.arguments).advanced(by: CallHeader(entry: entry).entryOffset)
                if pushDirectFrame(entry: entry, sp: sp, newSp: newSp, returnPC: pc) {
                    sp = newSp
                    return entry.next()
                }
            } else if callee.instance == callerInstance, let iseq = callee.instructionSequence, iseq.hasSmallFrameInit {
                let newSp = sp.advanced(by: immediate.arguments).advanced(by: iseq.entryOffset)
                if pushSmallFrame(iseq: iseq, function: callee, sp: sp, newSp: newSp, returnPC: pc) {
                    sp = newSp
                    return iseq.baseAddress.next()
                }
            }
        }
        (pc, sp) = try invoke(
            function: function,
            callerInstance: callerInstance,
            arguments: immediate.arguments,
            sp: sp, pc: pc, md: &md, ms: &ms
        )
        return pc.next()
    }

    mutating func returnCall(sp: inout Sp, pc: Pc, md: inout Md, ms: inout Ms, immediate: Instruction.ReturnCallOperand) throws -> (Pc, CodeSlot) {
        var pc = pc
        (pc, sp) = try tailInvoke(
            function: immediate.callee,
            callerInstance: currentInstance(sp: sp),
            arguments: immediate.arguments, frameBase: immediate.frameBase,
            sp: sp, pc: pc, md: &md, ms: &ms
        )
        return pc.next()
    }

    mutating func returnCallIndirect(sp: inout Sp, pc: Pc, md: inout Md, ms: inout Ms, immediate: Instruction.ReturnCallIndirectOperand) throws -> (Pc, CodeSlot) {
        var pc = pc
        let (function, callerInstance) = try prepareForIndirectCall(
            sp: sp, tableIndex: immediate.tableIndex, expectedType: immediate.type,
            address: immediate.index
        )
        (pc, sp) = try tailInvoke(
            function: function,
            callerInstance: callerInstance,
            arguments: immediate.arguments, frameBase: immediate.frameBase,
            sp: sp, pc: pc, md: &md, ms: &ms
        )
        return pc.next()
    }

    /// The function a `call_ref`/`return_call_ref` operand refers to.
    ///
    /// Read before the call sets up the callee's frame, whose header may overlap
    /// the operand's slot.
    @inline(__always)
    private func functionReference(sp: Sp, callee: VReg) throws -> InternalFunction {
        let value = sp[callee]
        guard !value.isNullRef else {
            throw Trap(.nullFunctionReference)
        }
        return InternalFunction(bitPattern: Int(value.storage))
    }

    mutating func callRef(sp: inout Sp, pc: Pc, md: inout Md, ms: inout Ms, immediate: Instruction.CallRefOperand) throws -> (Pc, CodeSlot) {
        var pc = pc
        let function = try functionReference(sp: sp, callee: immediate.callee)
        (pc, sp) = try invoke(
            function: function,
            callerInstance: currentInstance(sp: sp),
            arguments: immediate.arguments,
            sp: sp, pc: pc, md: &md, ms: &ms
        )
        return pc.next()
    }

    mutating func returnCallRef(sp: inout Sp, pc: Pc, md: inout Md, ms: inout Ms, immediate: Instruction.ReturnCallRefOperand) throws -> (Pc, CodeSlot) {
        var pc = pc
        let function = try functionReference(sp: sp, callee: immediate.callee)
        (pc, sp) = try tailInvoke(
            function: function,
            callerInstance: currentInstance(sp: sp),
            arguments: immediate.arguments, frameBase: immediate.frameBase,
            sp: sp, pc: pc, md: &md, ms: &ms
        )
        return pc.next()
    }

    mutating func brIfNull(sp: Sp, pc: Pc, immediate: Instruction.BrIfOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for the rationale.
        guard _fastPath(sp[immediate.condition].isNullRef) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    mutating func brIfNotNull(sp: Sp, pc: Pc, immediate: Instruction.BrIfOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for the rationale.
        guard _fastPath(!sp[immediate.condition].isNullRef) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }

    mutating func onEnter(sp: Sp, immediate: Instruction.OnEnterOperand) {
        let function = currentInstance(sp: sp).functions[Int(immediate)]
        self.store.value.engine.interceptor?.onEnterFunction(
            Function(handle: function, store: store.value)
        )
    }
    mutating func onExit(sp: Sp, immediate: Instruction.OnExitOperand) {
        let function = currentInstance(sp: sp).functions[Int(immediate)]
        self.store.value.engine.interceptor?.onExitFunction(
            Function(handle: function, store: store.value)
        )
    }

    mutating func breakpoint(sp: inout Sp, pc: Pc) throws -> (Pc, CodeSlot) {
        throw Breakpoint(
            sp: sp,
            // Throw `pc` value before the breakpoint was triggered to allow resumption in same place
            pc: pc - 1
        )
    }
}

// MARK: - Fused integer compare + branch
//
// These are the fused form of an integer comparison immediately followed by
// `br_if`/`br_if_not`. The translator emits one of these instead of writing the
// comparison result into a stack slot and reloading it in `brIf`, which removes
// one dispatch, one store and one load per loop back-edge.
//
// Only integers are fused: the complement of an integer comparison is another
// integer comparison (Eq<->Ne, LtS<->GeS, LtU<->GeU, GtS<->LeS, GtU<->LeU), so
// `br_if_not` needs no dedicated opcodes. Float comparisons have no complement
// because of NaN, so they are left unfused.
extension Execution {
    /// Fused `i32.eq` + `br_if`.
    @inline(__always)
    mutating func brIfI32Eq(sp: Sp, pc: Pc, immediate: Instruction.BrIfCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(sp[i32: immediate.lhs] == sp[i32: immediate.rhs]) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i32.ne` + `br_if`.
    @inline(__always)
    mutating func brIfI32Ne(sp: Sp, pc: Pc, immediate: Instruction.BrIfCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(sp[i32: immediate.lhs] != sp[i32: immediate.rhs]) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i32.lt_s` + `br_if`.
    @inline(__always)
    mutating func brIfI32LtS(sp: Sp, pc: Pc, immediate: Instruction.BrIfCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(sp[i32: immediate.lhs].signed < sp[i32: immediate.rhs].signed) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i32.lt_u` + `br_if`.
    @inline(__always)
    mutating func brIfI32LtU(sp: Sp, pc: Pc, immediate: Instruction.BrIfCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(sp[i32: immediate.lhs] < sp[i32: immediate.rhs]) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i32.gt_s` + `br_if`.
    @inline(__always)
    mutating func brIfI32GtS(sp: Sp, pc: Pc, immediate: Instruction.BrIfCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(sp[i32: immediate.lhs].signed > sp[i32: immediate.rhs].signed) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i32.gt_u` + `br_if`.
    @inline(__always)
    mutating func brIfI32GtU(sp: Sp, pc: Pc, immediate: Instruction.BrIfCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(sp[i32: immediate.lhs] > sp[i32: immediate.rhs]) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i32.le_s` + `br_if`.
    @inline(__always)
    mutating func brIfI32LeS(sp: Sp, pc: Pc, immediate: Instruction.BrIfCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(sp[i32: immediate.lhs].signed <= sp[i32: immediate.rhs].signed) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i32.le_u` + `br_if`.
    @inline(__always)
    mutating func brIfI32LeU(sp: Sp, pc: Pc, immediate: Instruction.BrIfCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(sp[i32: immediate.lhs] <= sp[i32: immediate.rhs]) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i32.ge_s` + `br_if`.
    @inline(__always)
    mutating func brIfI32GeS(sp: Sp, pc: Pc, immediate: Instruction.BrIfCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(sp[i32: immediate.lhs].signed >= sp[i32: immediate.rhs].signed) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i32.ge_u` + `br_if`.
    @inline(__always)
    mutating func brIfI32GeU(sp: Sp, pc: Pc, immediate: Instruction.BrIfCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(sp[i32: immediate.lhs] >= sp[i32: immediate.rhs]) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i64.eq` + `br_if`.
    @inline(__always)
    mutating func brIfI64Eq(sp: Sp, pc: Pc, immediate: Instruction.BrIfCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(sp[i64: immediate.lhs] == sp[i64: immediate.rhs]) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i64.ne` + `br_if`.
    @inline(__always)
    mutating func brIfI64Ne(sp: Sp, pc: Pc, immediate: Instruction.BrIfCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(sp[i64: immediate.lhs] != sp[i64: immediate.rhs]) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i64.lt_s` + `br_if`.
    @inline(__always)
    mutating func brIfI64LtS(sp: Sp, pc: Pc, immediate: Instruction.BrIfCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(sp[i64: immediate.lhs].signed < sp[i64: immediate.rhs].signed) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i64.lt_u` + `br_if`.
    @inline(__always)
    mutating func brIfI64LtU(sp: Sp, pc: Pc, immediate: Instruction.BrIfCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(sp[i64: immediate.lhs] < sp[i64: immediate.rhs]) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i64.gt_s` + `br_if`.
    @inline(__always)
    mutating func brIfI64GtS(sp: Sp, pc: Pc, immediate: Instruction.BrIfCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(sp[i64: immediate.lhs].signed > sp[i64: immediate.rhs].signed) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i64.gt_u` + `br_if`.
    @inline(__always)
    mutating func brIfI64GtU(sp: Sp, pc: Pc, immediate: Instruction.BrIfCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(sp[i64: immediate.lhs] > sp[i64: immediate.rhs]) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i64.le_s` + `br_if`.
    @inline(__always)
    mutating func brIfI64LeS(sp: Sp, pc: Pc, immediate: Instruction.BrIfCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(sp[i64: immediate.lhs].signed <= sp[i64: immediate.rhs].signed) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i64.le_u` + `br_if`.
    @inline(__always)
    mutating func brIfI64LeU(sp: Sp, pc: Pc, immediate: Instruction.BrIfCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(sp[i64: immediate.lhs] <= sp[i64: immediate.rhs]) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i64.ge_s` + `br_if`.
    @inline(__always)
    mutating func brIfI64GeS(sp: Sp, pc: Pc, immediate: Instruction.BrIfCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(sp[i64: immediate.lhs].signed >= sp[i64: immediate.rhs].signed) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
    /// Fused `i64.ge_u` + `br_if`.
    @inline(__always)
    mutating func brIfI64GeU(sp: Sp, pc: Pc, immediate: Instruction.BrIfCmpOperand) -> (Pc, CodeSlot) {
        // NOTE: See `brIf` for why this must stay a real branch (not a `csel`).
        guard _fastPath(sp[i64: immediate.lhs] >= sp[i64: immediate.rhs]) else {
            return pc.next()
        }
        return pc.advanced(by: Int(immediate.offset)).next()
    }
}
