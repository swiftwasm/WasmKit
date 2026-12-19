/// Layout shared by a generated call segment and the linker. The cold path
/// uses the same call operand as the interpreter to report stack exhaustion
/// with the unmodified frame chain.
struct CContinuationCall {
    let callee: FunctionIndex
    let arguments: Int
    let calleeEntryOffset: Int
    let isTyped: Bool

    // A valid entry offset includes the saved slots. This marker requests the
    // target's linked call operand instead of a baked-in donor offset.
    static let targetFrameOffset = -1
    // This variant prefixes the normal call record with the image address and
    // size. The VM still sees its ordinary operands and resume slot.
    static let targetFrameWithImage = -2

    private var usesTargetFrameOffset: Bool { calleeEntryOffset == Self.targetFrameOffset || linksFrameImage }
    private var linksFrameImage: Bool { calleeEntryOffset == Self.targetFrameWithImage }
    var frameOperandSlots: Int { linksFrameImage ? 2 : 0 }

    private enum Operand: Int {
        case calleePC
        case requiredBytes
        case slowHandler
        case rawCallee
        case argumentAndFrameOffsets
        case resumeHead
    }

    static var slotsBeforeResume: Int { Operand.resumeHead.rawValue }

    private static func frameOperands(_ callee: InstructionSequence) -> (CodeSlot, CodeSlot) {
        let image = callee.frameInit
        return (
            UInt64(UInt(bitPattern: image.baseAddress)),
            UInt64(image.count * MemoryLayout<StackSlot>.stride)
        )
    }

    #if os(Linux) && arch(x86_64) && !hasFeature(Embedded)
        static func rememberUncompiled(in store: Store, operands: UnsafeMutablePointer<CodeSlot>, entryOffset: Int) {
            let handler = operands + Operand.slowHandler.rawValue
            store.pendingCatalogCalls[UInt(bitPattern: handler)] = entryOffset
        }

        static func completePending(
            in store: Store, handler: UnsafeMutablePointer<CodeSlot>, call: Instruction.CallOperand, callee: InstructionSequence
        ) {
            guard !store.pendingCatalogCalls.isEmpty,
                let entryOffset = store.pendingCatalogCalls.removeValue(forKey: UInt(bitPattern: handler))
            else { return }
            let operands = handler - Operand.slowHandler.rawValue
            if entryOffset == targetFrameWithImage {
                guard callee.hasSmallFrameInit else { return }
                let (image, bytes) = frameOperands(callee)
                operands[-2] = image
                operands[-1] = bytes
            } else {
                guard entryOffset == targetFrameOffset || callee.entryOffset == entryOffset, callee.frameInit.isEmpty
                else { return }
            }
            operands[Operand.calleePC.rawValue] = UInt64(UInt(bitPattern: callee.baseAddress))
            operands[Operand.requiredBytes.rawValue] = UInt64(Int(call.spAddend.value) + callee.maxStackHeight * MemoryLayout<StackSlot>.stride)
        }
    #endif

    func cStackCheck(operands: String) -> String {
        """
        uint64_t *operands = \(operands);
        Sp end;
        __builtin_memcpy(&end, (const char *)state + WK_STACK_END_OFFSET, sizeof(end));
        if ((uintptr_t)end - (uintptr_t)sp <= operands[\(Operand.requiredBytes.rawValue)]) {
            WASMKIT_TC_MUSTTAIL return ((wasmkit_tc_exec)(uintptr_t)operands[\(Operand.slowHandler.rawValue)])(
                sp, operands + \(Operand.rawCallee.rawValue), md, ms, ireg, freg, state);
        }

        """
    }

    private static var cTargetStackPointer: String {
        let frameOffset = MemoryLayout<(VReg, LVReg)>.offset(of: \.1)!
        return """
            int32_t addend;
            __builtin_memcpy(&addend, (const char *)(operands + \(Operand.argumentAndFrameOffsets.rawValue)) + \(frameOffset), sizeof(addend));
            Sp new_sp = (Sp)((char *)sp + addend);
            """
    }

    private static var cEnterCallee: String {
        """
        new_sp[-3] = operands[\(Operand.rawCallee.rawValue)];
        new_sp[-2] = (uintptr_t)(operands + \(Operand.resumeHead.rawValue));
        new_sp[-1] = (uintptr_t)sp;
        uint64_t *entry = (uint64_t *)(uintptr_t)operands[\(Operand.calleePC.rawValue)];
        WASMKIT_TC_MUSTTAIL return ((wasmkit_tc_exec)(uintptr_t)*entry)(
            new_sp, entry + 1, md, ms, ireg, freg, state);

        """
    }

    /// Only a nonempty, small image reaches this helper. The caller checks
    /// the stack bound before dispatching. Weak, hidden linkage lets the
    /// catalog share one copy across generated translation units.
    static var cFrameDispatchSupport: String {
        """
        #ifndef WK_INITIALIZE_FRAME_AND_DISPATCH
        #define WK_INITIALIZE_FRAME_AND_DISPATCH
        WASMKIT_TC_CC __attribute__((weak, visibility("hidden"), noinline))
        void wk_initialize_frame_and_dispatch(Sp sp, Pc pc, Md md, Ms ms, uint64_t ireg, double freg,
                                              WASMKIT_TC_CONTEXT void *state) {
            uint64_t *operands = pc;
            \(cTargetStackPointer)
            size_t bytes = operands[-1];
            const char *src = (const char *)(uintptr_t)operands[-2];
            char *dst = (char *)(new_sp - \(StackLayout.numberOfSavingSlots)) - bytes;
            if (bytes >= 64) {
                __builtin_memcpy_inline(dst, src, 64);
                __builtin_memcpy_inline(dst + bytes - 64, src + bytes - 64, 64);
            } else if (bytes >= 32) {
                __builtin_memcpy_inline(dst, src, 32);
                __builtin_memcpy_inline(dst + bytes - 32, src + bytes - 32, 32);
            } else if (bytes >= 16) {
                __builtin_memcpy_inline(dst, src, 16);
                __builtin_memcpy_inline(dst + bytes - 16, src + bytes - 16, 16);
            } else {
                __builtin_memcpy_inline(dst, src, 8);
            }
            \(cEnterCallee)
        }
        #endif

        """
    }

    var cDispatch: String {
        let newSP = usesTargetFrameOffset ? Self.cTargetStackPointer : "Sp new_sp = sp + \(arguments + calleeEntryOffset);"
        let linkedImageDispatch =
            linksFrameImage
            ? """
            if (operands[-1] != 0) {
                WASMKIT_TC_MUSTTAIL return wk_initialize_frame_and_dispatch(sp, operands, md, ms, ireg, freg, state);
            }
            """
            : ""
        return """
            WK_COUNT_CALL();
            \(newSP)
            \(linkedImageDispatch)
            \(Self.cEnterCallee)
            """
    }

    /// The continuation's own operands follow the returned sequence.
    func link(in instance: Instance, resume: CodeSlot, allowUncompiled: Bool = false) throws -> [CodeSlot] {
        let function = instance.handle.functions[Int(callee)]
        let store = instance.store
        guard function.isWasm, function.wasm.instance == instance.handle else {
            throw AOTError("continuation call requires a local function")
        }
        guard let iseq = function.compiledIseq() else {
            guard allowUncompiled && !isTyped else { throw AOTError("continuation call requires a compiled function") }
            let wasm = function.wasm
            let delta =
                arguments
                + StackLayout.entryOffset(
                    type: store.engine.resolveType(wasm.type),
                    localSlotCount: wasm.numberOfNonParameterLocalSlots, codeSize: wasm.codeSize)
            guard LVReg.canRepresent(slotIndex: delta) else {
                throw AOTError("linked continuation call exceeds the frame slot range")
            }
            let call = Instruction.CallOperand(
                rawCallee: UInt64(UInt(bitPattern: function.bitPattern)),
                arguments: VReg(slotIndex: arguments), spAddend: LVReg(slotIndex: delta))
            // The normal compiling-call handler rewrites itself at operand
            // slot 2 and returns to the native resume head.
            let handler = Instruction.compilingCall(call).headSlot(threadingModel: store.engine.configuration.threadingModel)
            var slots = Array(repeating: CodeSlot(0), count: frameOperandSlots)
            slots += [0, UInt64.max, handler]
            call.emit { slots.append($0) }
            slots.append(resume)
            return slots
        }
        guard !isTyped || iseq.entryOffset == calleeEntryOffset else {
            throw AOTError("typed continuation call requires a compatible frame layout")
        }
        let delta = arguments + iseq.entryOffset
        guard LVReg.canRepresent(slotIndex: delta) else {
            throw AOTError("linked continuation call exceeds the frame slot range")
        }
        let operand = Instruction.CallOperand(
            rawCallee: UInt64(UInt(bitPattern: function.bitPattern)),
            arguments: VReg(slotIndex: arguments), spAddend: LVReg(slotIndex: delta))
        let requiredBytes = UInt64((delta + iseq.maxStackHeight) * MemoryLayout<StackSlot>.stride)
        let canInitializeFrame = linksFrameImage ? iseq.hasSmallFrameInit : iseq.frameInit.isEmpty
        let needsVMCall = !isTyped && ((!usesTargetFrameOffset && iseq.entryOffset != calleeEntryOffset) || !canInitializeFrame)
        var slots: [CodeSlot] = []
        if linksFrameImage {
            let (image, bytes) = Self.frameOperands(iseq)
            slots += [image, bytes]
        }
        slots += [
            isTyped ? 0 : UInt64(UInt(bitPattern: iseq.baseAddress)), needsVMCall ? UInt64.max : requiredBytes,
            store.engine.internalCallSlowSlot,
        ]
        operand.emit { slots.append($0) }
        slots.append(resume)
        assert(slots.count == frameOperandSlots + Operand.resumeHead.rawValue + 1)
        // A typed call uses a native return address and consumes the operand
        // record in place. Its slow stack-exhaustion path always traps.
        if isTyped { slots.removeLast() }
        return slots
    }
}
enum ContinuationCallTarget {
    case direct(FunctionIndex)
    case indirect(type: UInt32, table: UInt32)
}

enum CContinuationSite {
    case direct(CContinuationCall)
    case indirect(type: UInt32, arguments: Int, selector: Int)

    var isTyped: Bool {
        if case .direct(let call) = self { return call.isTyped }
        return false
    }

    var slotsBeforeResume: Int {
        switch self {
        case .direct(let call): return CContinuationCall.slotsBeforeResume + call.frameOperandSlots
        case .indirect: return 3  // The handler plus the two CallIndirectOperand slots.
        }
    }

    var frameOperandSlots: Int {
        if case .direct(let call) = self { return call.frameOperandSlots }
        return 0
    }
}
