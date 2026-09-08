import _CWasmKit

/// An execution state of an invocation of exported function.
///
/// Each new invocation through exported function has a separate ``Execution``
/// even though the invocation happens during another invocation.
struct Execution: ~Copyable {
    /// The reference to the ``Store`` associated with the execution.
    let store: StoreRef

    /// The end of the VM stack space.
    private let stackEnd: UnsafeMutablePointer<StackSlot>
    /// The error trap thrown during execution.
    /// This property must not be assigned to be non-nil more than once.
    /// - Note: If the trap is set, it must be released manually.
    private var trap: (error: UnsafeRawPointer, sp: Sp)? = nil

    /// The stack of active exception handlers for `try_table` blocks.
    var exceptionHandlers: [ExceptionHandler] = []

    /// Storage for caught exceptions that may be referenced via `exnref`.
    var storedExceptions: [WasmKitException] = []

    /// An active exception handler entry registered by a `try_table` block.
    struct ExceptionHandler {
        /// The tag to match, `nil` for `catch_all`/`catch_all_ref`.
        let tag: InternalTag?
        /// Whether this handler pushes an `exnref` (`catch_ref`/`catch_all_ref`).
        let isRef: Bool
        /// The `sp` to restore when this handler catches.
        let sp: Sp
        /// The `pc` to jump to when this handler catches.
        let targetPC: Pc
        /// The register offset where payload values should be written (relative to `sp`).
        let payloadRegBase: VReg
    }

    #if WasmDebuggingSupport
        package init(store: StoreRef, stackEnd: UnsafeMutablePointer<StackSlot>) {
            self.store = store
            self.stackEnd = stackEnd
        }
    #endif

    /// Executes the given closure with a new execution state associated with
    /// the given ``Store`` instance.
    static func with<T>(
        store: StoreRef,
        body: (inout Execution, Sp) throws -> T
    ) rethrows -> T {
        let limit = store.value.engine.configuration.stackSize / MemoryLayout<StackSlot>.stride
        let valueStack = UnsafeMutablePointer<StackSlot>.allocate(capacity: limit)
        defer {
            valueStack.deallocate()
        }
        var context = Execution(store: store, stackEnd: valueStack.advanced(by: limit))
        return try body(&context, valueStack)
    }

    /// Gets the current instance from the stack pointer.
    @inline(__always)
    func currentInstance(sp: Sp) -> InternalInstance {
        sp.currentInstance.unsafelyUnwrapped
    }

    struct CallStack: Sequence {
        /// An iterator for the call frames in the VM stack.
        struct FrameIterator: IteratorProtocol {
            struct Element {
                let pc: Pc
                let sp: Sp
            }

            /// The stack pointer currently traversed.
            private var sp: Sp?

            init(sp: Sp) {
                self.sp = sp
            }

            mutating func next() -> Element? {
                guard let sp = self.sp, let pc = sp.returnPC else {
                    // Reached the root frame, whose stack pointer is nil.
                    return nil
                }
                self.sp = sp.previousSP
                return Element(pc: pc, sp: sp)
            }
        }

        let sp: Sp

        func makeIterator() -> FrameIterator {
            FrameIterator(sp: self.sp)
        }
    }

    static func captureBacktrace(sp: Sp, store: Store) -> Backtrace {
        let callStack = CallStack(sp: sp)
        var symbols: [Backtrace.Symbol] = []

        for frame in callStack {
            guard let function = frame.sp.currentFunction else {
                symbols.append(.init(name: nil, address: frame.pc))
                continue
            }
            let symbolName = store.nameRegistry.symbolicate(.wasm(function))
            symbols.append(.init(name: symbolName, address: frame.pc))
        }
        return Backtrace(symbols: symbols)
    }

    /// Lays the callee's frame-initialisation image (zeroed locals followed by
    /// the constant pool) over the new frame's local/constant area.
    ///
    /// The image is one contiguous buffer built at translation time, so this is a
    /// single copy rather than a `memset` of the locals plus a `memcpy` of the
    /// pool -- and small images are copied inline. That matters more than it
    /// looks: the images are tiny (2 slots for `fibonacci-rec`'s only function,
    /// ~16 on average across the wasmi-benchmarks suite), so a libc call costs
    /// several times the copy itself. Before this was inlined, `_platform_memmove`
    /// plus its lazy-binding stub took ~20% of `fibonacci-rec`'s samples.
    @inline(__always)
    private func initializeFrame(sp: Sp, iseq: InstructionSequence) {
        let image = iseq.frameInit
        guard let src = image.baseAddress else { return }
        let count = image.count
        let dst = UnsafeMutableRawPointer(sp).assumingMemoryBound(to: UntypedValue.self)
        // Straight-line, overlapping head/tail copies. Written out rather than
        // looped so that no loop remains for the optimizer to turn back into a
        // `memcpy` call.
        if count >= 8 {
            if count > Self.inlineFrameInitLimit {
                // `copyMemory` rather than `update(from:count:)`: the latter emits
                // an overlap check that is dead here (the image lives in the iseq
                // allocation, never on the VM stack).
                UnsafeMutableRawPointer(dst).copyMemory(
                    from: UnsafeRawPointer(src), byteCount: count * MemoryLayout<UntypedValue>.stride
                )
                return
            }
            Self.copy8(dst, src, 0)
            Self.copy8(dst, src, count - 8)
        } else if count >= 4 {
            Self.copy4(dst, src, 0)
            Self.copy4(dst, src, count - 4)
        } else if count >= 2 {
            Self.copyPair(dst, src, 0)
            Self.copyPair(dst, src, count - 2)
        } else if count == 1 {
            dst[0] = src[0]
        }
    }

    /// The largest frame-init image copied without calling `memcpy`.
    static var inlineFrameInitLimit: Int { 16 }

    /// The `> inlineFrameInitLimit` branch of ``initializeFrame(sp:iseq:)``,
    /// spelled out separately for handlers that must contain no call at all and
    /// therefore refuse larger images rather than reaching `memcpy`.
    ///
    /// - Precondition: `count <= inlineFrameInitLimit`.
    @inline(__always)
    static func copySmallImage(
        _ dst: UnsafeMutablePointer<UntypedValue>, _ src: UnsafePointer<UntypedValue>, _ count: Int
    ) {
        if count >= 8 {
            copy8(dst, src, 0)
            copy8(dst, src, count - 8)
        } else if count >= 4 {
            copy4(dst, src, 0)
            copy4(dst, src, count - 4)
        } else if count >= 2 {
            copyPair(dst, src, 0)
            copyPair(dst, src, count - 2)
        } else if count == 1 {
            dst[0] = src[0]
        }
    }

    /// Copies two slots as one 16-byte unit, so this lowers to a single
    /// `ldr q`/`str q` pair rather than two `ldr`/`str`.
    @inline(__always)
    static func copyPair(
        _ dst: UnsafeMutablePointer<UntypedValue>, _ src: UnsafePointer<UntypedValue>, _ o: Int
    ) {
        let bytes = UnsafeRawPointer(src + o).loadUnaligned(as: SIMD2<UInt64>.self)
        UnsafeMutableRawPointer(dst + o).storeBytes(of: bytes, as: SIMD2<UInt64>.self)
    }

    @inline(__always)
    static func copy4(
        _ dst: UnsafeMutablePointer<UntypedValue>, _ src: UnsafePointer<UntypedValue>, _ o: Int
    ) {
        copyPair(dst, src, o)
        copyPair(dst, src, o + 2)
    }

    @inline(__always)
    static func copy8(
        _ dst: UnsafeMutablePointer<UntypedValue>, _ src: UnsafePointer<UntypedValue>, _ o: Int
    ) {
        copy4(dst, src, o)
        copy4(dst, src, o + 4)
    }

    /// Pushes a new call frame to the VM stack.
    ///
    /// - Parameter needsMemoryRestoreOnReturn: whether returning from this frame
    ///   has to switch `md`/`ms` back, i.e. whether the callee runs in a different
    ///   instance than the caller. See ``Sp/rawReturnPC``.
    @inline(__always)
    func pushFrame(
        iseq: InstructionSequence,
        function: EntityHandle<WasmFunctionEntity>,
        sp: Sp, returnPC: Pc,
        spAddend: VReg,
        needsMemoryRestoreOnReturn: Bool
    ) throws -> Sp {
        // `spAddend` is a pre-shifted byte offset, so this is a plain byte add
        // rather than a shifted one.
        let newSp = UnsafeMutableRawPointer(sp)
            .advanced(by: Int(spAddend.byteOffset))
            .assumingMemoryBound(to: StackSlot.self)
        try checkStackBoundary(newSp.advanced(by: iseq.maxStackHeight))
        initializeFrame(sp: newSp, iseq: iseq)
        newSp.previousSP = sp
        newSp.setReturnPC(returnPC, needsMemoryRestore: needsMemoryRestoreOnReturn)
        newSp.currentFunction = function
        return newSp
    }

    /// The call-free form of ``pushFrame(iseq:function:sp:returnPC:spAddend:needsMemoryRestoreOnReturn:)``
    /// for a callee in the caller's own instance.
    ///
    /// Returns `nil` instead of throwing or calling out when the frame would
    /// overflow the VM stack or its init image is too large to copy inline; the
    /// caller hands those cases to a handler that can afford a stack frame.
    /// Building a `Trap` needs a `bl` (a type-metadata accessor and
    /// `swift_allocError`) and so does `memcpy`, and a single `bl` anywhere in a
    /// handler costs a prologue and epilogue on *every* execution of it.
    ///
    /// The saved-PC flag is always left clear: this only lays out same-instance
    /// frames, so the matching ``_return`` stays on its fast path.
    @inline(__always)
    func pushFrameWithoutCalling(
        iseq: InstructionSequence,
        function: EntityHandle<WasmFunctionEntity>,
        sp: Sp, returnPC: Pc,
        spAddend: VReg
    ) -> Sp? {
        // `spAddend` is a pre-shifted byte offset, so this is a plain byte add.
        let newSp = Sp(UnsafeMutableRawPointer(sp).advanced(by: Int(spAddend.byteOffset)).assumingMemoryBound(to: StackSlot.self))
        guard _fastPath(newSp.advanced(by: iseq.maxStackHeight) < stackEnd) else { return nil }
        let image = iseq.frameInit
        if let src = image.baseAddress {
            let count = image.count
            guard _fastPath(count <= Self.inlineFrameInitLimit) else { return nil }
            Self.copySmallImage(
                UnsafeMutableRawPointer(newSp).assumingMemoryBound(to: UntypedValue.self), src, count
            )
        }
        newSp.previousSP = sp
        newSp.setReturnPC(returnPC, needsMemoryRestore: false)
        newSp.currentFunction = function
        return newSp
    }

    /// Pops the current frame from the VM stack, restoring `md`/`ms` for the
    /// caller's instance.
    ///
    /// Only the cross-instance return path (``Execution/returnCrossInstance``)
    /// goes through here; the common intra-module return is ``Execution/_return``,
    /// which does the same two loads without any of this.
    @inline(__always)
    func popFrameRestoringCurrentMemory(sp: inout Sp, pc: inout Pc, md: inout Md, ms: inout Ms) {
        let oldSp = sp
        let rawReturnPC = oldSp.rawReturnPC
        sp = oldSp.previousSP.unsafelyUnwrapped
        pc = Pc(bitPattern: UInt(rawReturnPC & ~Sp.returnPCNeedsMemoryRestore)).unsafelyUnwrapped
        guard let instance = sp.currentInstance else {
            // The root frame of an invocation has no function and no memory; the
            // next instruction is `endOfExecution`.
            CurrentMemory.assignNil(md: &md, ms: &ms)
            return
        }
        CurrentMemory.mayUpdateCurrentInstance(instance: instance, md: &md, ms: &ms)
    }
}

/// An unmanaged reference to a ``Store`` instance.
/// - Note: This is used to avoid ARC overhead during VM execution.
struct StoreRef {
    private let _value: Unmanaged<Store>

    var value: Store {
        _value.takeUnretainedValue()
    }

    init(_ value: __shared Store) {
        self._value = .passUnretained(value)
    }
}

/// A slot of VM stack
typealias StackSlot = UInt64

/// A slot of code sequence
typealias CodeSlot = UInt64

/// The "m"emory "d"ata storage intended to be bound to a physical register.
/// Stores the base address of the default memory of the current execution context.
typealias Md = UnsafeMutableRawPointer?
/// The "m"emory "s"ize intended to be bound to a physical register.
/// Stores the size of the default memory of the current execution context.
///
/// Unsigned, matching the `Ms` typedef in `_CWasmKit.h`, so that the bounds check in a
/// load/store handler is a single unsigned compare: a signed `Ms` made the compiler put a
/// `tbnz ms, #63` sign test in front of every one of them.
typealias Ms = UInt
/// The "s"tack "p"ointer intended to be bound to a physical register.
/// Stores the base address of the current frame's register storage.
typealias Sp = UnsafeMutablePointer<StackSlot>
/// The program counter pointing to the current instruction.
/// - Note: This pointer is mutable to allow patching the instruction during execution.
///         For example, "compile" VM instruction lazily compiles the callee function and
///         replaces the instruction with the "internalCall" instruction to bypass
///         "is compiled" check on the next execution.
typealias Pc = UnsafeMutablePointer<CodeSlot>

extension Sp {
    subscript<R: FixedWidthInteger>(_ index: R) -> UntypedValue {
        get {
            return UntypedValue(storage: self[Int(index)])
        }
        nonmutating set {
            self[Int(index)] = newValue.storage
            return
        }
    }

    subscript<R: ShiftedVReg>(_ index: R) -> UntypedValue {
        get {
            return UntypedValue(storage: read(shifted: index))
        }
        nonmutating set {
            write(shifted: index, newValue)
        }
    }

    private func read<T: FixedWidthInteger, R: ShiftedVReg>(shifted index: R) -> T {
        return UnsafeRawPointer(self).advanced(by: Int(index.value)).withMemoryRebound(to: T.self, capacity: 1) {
            $0.pointee
        }
    }
    private func read<T: FixedWidthInteger, R: FixedWidthInteger>(_ index: R) -> T {
        return self.advanced(by: Int(index)).withMemoryRebound(to: T.self, capacity: 1) {
            $0.pointee
        }
    }
    private func write<R: ShiftedVReg>(shifted index: R, _ value: UntypedValue) {
        UnsafeMutableRawPointer(self).advanced(by: Int(index.value)).storeBytes(of: value.storage, as: UInt64.self)
    }
    private func write<R: FixedWidthInteger>(_ index: R, _ value: UntypedValue) {
        self[Int(index)] = value
    }

    subscript<R: ShiftedVReg>(i32 index: R) -> UInt32 {
        get { return read(shifted: index) }
        nonmutating set { write(shifted: index, .i32(newValue)) }
    }
    subscript<R: ShiftedVReg>(i64 index: R) -> UInt64 {
        get { return read(shifted: index) }
        nonmutating set { write(shifted: index, .i64(newValue)) }
    }
    subscript<R: ShiftedVReg>(f32 index: R) -> Float32 {
        get { return Float32(bitPattern: read(shifted: index)) }
        nonmutating set { write(shifted: index, .f32(newValue)) }
    }
    subscript<R: ShiftedVReg>(f64 index: R) -> Float64 {
        get { return Float64(bitPattern: read(shifted: index)) }
        nonmutating set { write(shifted: index, .f64(newValue)) }
    }

    /// An `f32` slot seen as the two-lane vector it already is: the value in lane 0 and
    /// the slot's zero high half in lane 1.
    ///
    /// Reading and writing the whole slot keeps an `f32` computation inside the FP
    /// register file (`ldr d` / `str d`) instead of moving the 32-bit result to a GPR
    /// just to zero-extend it into the 8-byte slot (`fmov wN, sN`, 3-4 cycles on 2 of a
    /// P core's 4 FP units). Only operations that map `+0.0` back to `+0.0` may use it,
    /// so that lane 1 stays zero and the `UntypedValue` invariant holds; see the
    /// `SIMD2<Float32>` extension in `Value.swift` and `.track/issues/043`.
    subscript<R: ShiftedVReg>(f32x2 index: R) -> SIMD2<Float32> {
        get { return unsafeBitCast(read(shifted: index) as UInt64, to: SIMD2<Float32>.self) }
        nonmutating set {
            write(shifted: index, UntypedValue(storage: unsafeBitCast(newValue, to: UInt64.self)))
        }
    }

    /// An `i32` slot seen as two lanes, for the `i32 -> f32` converts. Read only: the
    /// converts write their result through ``subscript(f32x2:)``.
    subscript<R: ShiftedVReg>(i32x2 index: R) -> SIMD2<UInt32> {
        get { return unsafeBitCast(read(shifted: index) as UInt64, to: SIMD2<UInt32>.self) }
    }

    /// An `f32` whose slot write goes through the FP register file.
    ///
    /// For the handful of `f32`-producing operations that cannot run two-lane -- `div`
    /// (`+0.0 / +0.0` is a NaN), `demote` and the `i64 -> f32` converts (their source is
    /// a single 64-bit value) -- the result is combined with an explicit zero high half
    /// (`mov vN.s[1], wzr`) instead of crossing to a GPR. Same instruction count as the
    /// `fmov`, without the FP-to-GPR crossing.
    subscript<R: ShiftedVReg>(f32v index: R) -> Float32 {
        get { return Float32(bitPattern: read(shifted: index)) }
        nonmutating set {
            let pair = SIMD2<UInt32>(newValue.bitPattern, 0)
            write(shifted: index, UntypedValue(storage: unsafeBitCast(pair, to: UInt64.self)))
        }
    }

    subscript<R: FixedWidthInteger>(i32 index: R) -> UInt32 {
        get { return read(index) }
        nonmutating set { write(index, .i32(newValue)) }
    }
    subscript<R: FixedWidthInteger>(i64 index: R) -> UInt64 {
        get { return read(index) }
        nonmutating set { write(index, .i64(newValue)) }
    }
    subscript<R: FixedWidthInteger>(f32 index: R) -> Float32 {
        get { return Float32(bitPattern: read(index)) }
        nonmutating set { write(index, .f32(newValue)) }
    }
    subscript<R: FixedWidthInteger>(f64 index: R) -> Float64 {
        get { return Float64(bitPattern: read(index)) }
        nonmutating set { write(index, .f64(newValue)) }
    }

    func loadValue(at reg: VReg, type: ValueType) -> Value {
        switch type {
        case .v128:
            let lo = self[reg].storage
            let hi = self[reg.nextSlot].storage
            return .v128(V128Storage(lo: lo, hi: hi).value)
        case .i32, .i64, .f32, .f64, .ref:
            return self[reg].cast(to: type)
        }
    }

    func storeValue(_ value: Value, at reg: VReg, type: ValueType) {
        switch type {
        case .v128:
            guard case .v128(let v) = value else {
                preconditionFailure("type mismatch: expected v128, got \(value)")
            }
            let storage = V128Storage(v)
            self[reg] = UntypedValue(storage: storage.lo)
            self[reg.nextSlot] = UntypedValue(storage: storage.hi)
        case .i32, .i64, .f32, .f64, .ref:
            self[reg] = UntypedValue(value)
        }
    }

    // MARK: - Special slots

    /// The current executing function.
    var currentFunction: EntityHandle<WasmFunctionEntity>? {
        get { return EntityHandle<WasmFunctionEntity>(bitPattern: UInt(self[-3].i64)) }
        nonmutating set { self[-3] = UInt64(UInt(bitPattern: newValue?.bitPattern ?? 0)) }
    }

    /// The bit of ``rawReturnPC`` that marks a frame whose return has to switch
    /// `md`/`ms` back to the caller's instance.
    ///
    /// A `Pc` points into an instruction sequence of 8-byte `CodeSlot`s, so the
    /// low three bits of the saved PC are always zero and free to carry a flag.
    static var returnPCNeedsMemoryRestore: UInt64 { 1 }

    /// The raw saved-PC slot of the current frame: the caller's `Pc` with
    /// ``returnPCNeedsMemoryRestore`` possibly set. Only ``Execution/popFrame``
    /// looks at the flag; everything else goes through ``returnPC``.
    var rawReturnPC: UInt64 {
        get { return self[-2] }
        nonmutating set { self[-2] = newValue }
    }

    /// The return program counter of the current frame.
    var returnPC: Pc? {
        get { return Pc(bitPattern: UInt(self[-2] & ~Sp.returnPCNeedsMemoryRestore)) }
        nonmutating set { self[-2] = UInt64(UInt(bitPattern: newValue)) }
    }

    /// Records the caller's `Pc` together with whether returning to it has to
    /// restore `md`/`ms`.
    nonmutating func setReturnPC(_ pc: Pc, needsMemoryRestore: Bool) {
        self[-2] = UInt64(UInt(bitPattern: pc)) | (needsMemoryRestore ? Sp.returnPCNeedsMemoryRestore : 0)
    }

    /// The previous stack pointer of the current frame.
    var previousSP: Sp? {
        get { return Sp(bitPattern: UInt(self[-1])) }
        nonmutating set { self[-1] = UInt64(UInt(bitPattern: newValue)) }
    }

    var currentInstance: InternalInstance? {
        currentFunction?.instance
    }
}

extension Pc {
    /// Reads a value from the current program counter and advances the pointer.
    mutating func read<T>(_: T.Type = T.self) -> T {
        assert(MemoryLayout<T>.stride == 8)
        let value = self.withMemoryRebound(to: T.self, capacity: 1) { $0.pointee }
        self += 1
        return value
    }

    func next() -> (Pc, CodeSlot) {
        return (self.advanced(by: 1), pointee)
    }

    /// The dispatch pair a branch handler hands back: *this* slot, which holds
    /// the next handler's pointer, together with that pointer.
    ///
    /// Unlike ``next()`` the `Pc` returned is the head slot itself, not the slot
    /// after it; the generated wrapper adds the one slot (see
    /// `VMGen.Instruction.dispatchesToBranchTarget`). Both arms of a conditional
    /// branch then end in the *same* two operations differing in one operand, so
    /// LLVM sinks the load into a single dispatch site and the `+ 1` with it --
    /// which is the whole shape: `add x1, x1, x8; ldr x5, [x1], #0x8; br x5`,
    /// reached by falling through on the guest-taken path. Computing the `+ 1`
    /// per arm instead (what ``next()`` in each arm produces) leaves two
    /// operands differing, so only the load sinks and each arm pays its own
    /// `add` plus, for the fall-through, a `b` into the shared tail -- the
    /// `.Lfall: add; b .Ljoin` of issue 026.
    @inline(__always)
    func dispatch() -> (Pc, CodeSlot) {
        return (self, pointee)
    }
}

/// Executes a WebAssembly function.
///
/// - Parameters:
///   - store: The store instance.
///   - function: The function to be executed.
///   - type: The function type.
///   - arguments: The arguments to be passed to the function.
///   - callerInstance: The instance that called the function.
/// - Returns: The result values of the function.
@inline(never)
func executeWasm(
    store: Store,
    function handle: InternalFunction,
    type: FunctionType,
    arguments: [Value]
) throws -> [Value] {
    // NOTE: `store` variable must not outlive this function
    let store = StoreRef(store)
    return try Execution.with(store: store) { (stack, sp) in
        // Advance the stack pointer to be able to reference negative indices
        // for saving slots.
        let sp = sp.advanced(by: FrameHeaderLayout.numberOfSavingSlots)
        // Mark root stack pointer and current function as nil.
        sp.previousSP = nil
        sp.currentFunction = nil
        let layout = FrameHeaderLayout(type: type)
        try FrameHeaderLayout.checkFitsVRegRange(layout.size)
        for (index, argument) in arguments.enumerated() {
            let reg = VReg(slotIndex: layout.size) + layout.paramReg(index)
            sp.storeValue(argument, at: reg, type: type.parameters[index])
        }

        try withUnsafeTemporaryAllocation(of: CodeSlot.self, capacity: 2) { rootISeq in
            rootISeq[0] = Instruction.endOfExecution.headSlot(
                threadingModel: store.value.engine.configuration.threadingModel
            )
            try stack.execute(
                sp: sp,
                pc: rootISeq.baseAddress!,
                handle: handle,
                type: type
            )
        }
        return type.results.enumerated().map { (i, resultType) in
            let reg = VReg(slotIndex: layout.size) + layout.returnReg(i)
            return sp.loadValue(at: reg, type: resultType)
        }
    }
}

extension Execution {
    #if WasmDebuggingSupport

        /// Counterpart to the free `executeWasm` function but implemented as a method of `Execution`,
        /// Useful for representation of debugger state that needs to own `Execution`'s memory.
        mutating func executeWasm(
            threadingModel: EngineConfiguration.ThreadingModel,
            function handle: InternalFunction,
            type: FunctionType,
            arguments: [Value],
            sp: Sp,
            pc: Pc
        ) throws -> [Value] {
            // Advance the stack pointer to be able to reference negative indices
            // for saving slots.
            let sp = sp.advanced(by: FrameHeaderLayout.numberOfSavingSlots)
            // Mark root stack pointer and current function as nil.
            sp.previousSP = nil
            sp.currentFunction = nil
            let layout = FrameHeaderLayout(type: type)
            try FrameHeaderLayout.checkFitsVRegRange(layout.size)
            for (index, argument) in arguments.enumerated() {
                let reg = VReg(slotIndex: layout.size) + layout.paramReg(index)
                sp.storeValue(argument, at: reg, type: type.parameters[index])
            }

            try self.execute(
                sp: sp,
                pc: pc,
                handle: handle,
                type: type
            )

            return type.results.enumerated().map { (i, resultType) in
                let reg = VReg(slotIndex: layout.size) + layout.returnReg(i)
                return sp.loadValue(at: reg, type: resultType)
            }
        }

    #endif

    /// A namespace for the "current memory" (Md and Ms) management.
    enum CurrentMemory {
        /// Assigns the current memory to the given internal memory.
        @inline(__always)
        private static func assign(md: inout Md, ms: inout Ms, memory: InternalMemory) {
            memory.withValue { assign(md: &md, ms: &ms, memory: &$0) }
        }

        /// Assigns the current memory to the given memory entity.
        @inline(__always)
        static func assign(md: inout Md, ms: inout Ms, memory: inout MemoryEntity) {
            md = memory.baseAddress
            // For shared memory this is the guard-page reservation, not the committed size,
            // so the software check never rejects a valid address that another thread just
            // grew into; the guard pages enforce the real bound. For non-shared memory it is
            // the committed size (the tight software bound).
            ms = UInt(bitPattern: memory.boundsCheckLimit)
            wasmkit_trap_guard_set_current_memory(md, memory.trapGuardReservationSize)
        }

        /// Assigns the current memory to nil.
        @inline(__always)
        static func assignNil(md: inout Md, ms: inout Ms) {
            md = nil
            ms = 0
            wasmkit_trap_guard_set_current_memory(md, 0)
        }

        /// Updates the current memory if the instance has changed.
        @inline(__always)
        static func mayUpdateCurrentInstance(
            instance: InternalInstance,
            from lastInstance: InternalInstance?,
            md: inout Md, ms: inout Ms
        ) {
            if lastInstance != instance {
                mayUpdateCurrentInstance(instance: instance, md: &md, ms: &ms)
            }
        }

        /// Updates the current memory if the instance has the default memory instance.
        @inline(__always)
        static func mayUpdateCurrentInstance(instance: InternalInstance, md: inout Md, ms: inout Ms) {
            guard let memory = instance.memories.first else {
                assignNil(md: &md, ms: &ms)
                return
            }
            CurrentMemory.assign(md: &md, ms: &ms, memory: memory)
        }
    }

    /// An ``Error`` thrown when the execution normally ends.
    struct EndOfExecution: Error, @unchecked Sendable {
        let sp: Sp
    }

    /// An ``Error`` thrown when a breakpoint is triggered.
    struct Breakpoint: Error, @unchecked Sendable {
        let sp: Sp
        let pc: Pc
    }

    /// The entry point for the execution of the WebAssembly function.
    @inline(never)
    mutating func execute(
        sp: Sp, pc: Pc,
        handle: InternalFunction,
        type: FunctionType
    ) throws {
        var sp: Sp = sp
        var md: Md = nil
        var ms: Ms = 0
        var pc = pc
        (pc, sp) = try invoke(
            function: handle,
            callerInstance: nil,
            spAddend: VReg(slotIndex: FrameHeaderLayout.size(of: type)),
            sp: sp, pc: pc, md: &md, ms: &ms
        )
        do {
            switch self.store.value.engine.configuration.threadingModel {
            case .direct:
                try runDirectThreaded(sp: sp, pc: pc, md: md, ms: ms)
            case .token:
                try runTokenThreaded(sp: &sp, pc: &pc, md: &md, ms: &ms)
            }
        } catch is EndOfExecution {
            return
        }
    }

    /// Starts the main execution loop using the direct threading model.
    @inline(never)
    mutating func runDirectThreaded(
        sp: Sp, pc: Pc, md: Md, ms: Ms
    ) throws {
        #if os(WASI) || $Embedded
            fatalError("Direct threading is not supported on this platform")
        #else
            var sp = sp
            var pc = pc
            var md = md
            var ms = ms
            let shouldUseMprotectTrapGuards = store.value.engine.configuration.memoryBoundsChecking == .mprotect
            let storeValue = store.value
            while true {
                let handler = pc.read(wasmkit_tc_exec.self)
                try withUnsafeMutablePointer(to: &self) { execution in
                    if shouldUseMprotectTrapGuards {
                        let trapped: Bool = {
                            let statePtr = UnsafeMutableRawPointer(execution)
                            var context = WasmKitDirectThreadedTrapGuardContext(
                                exec: handler,
                                sp: sp,
                                pc: pc,
                                md: md,
                                ms: ms,
                                state: statePtr
                            )
                            return wasmkit_trap_guard_run(wasmkit_direct_threaded_trap_guard_entry, &context)
                        }()
                        if trapped {
                            throw Trap(.memoryOutOfBounds).withBacktrace(Self.captureBacktrace(sp: sp, store: storeValue))
                        }
                    } else {
                        wasmkit_tc_start(handler, sp, pc, md, ms, execution)
                    }
                }
                guard let (rawError, trappingSp) = self.trap else { return }
                let error = unsafeBitCast(rawError, to: Error.self)
                // Manually release the error object because the trap is caught in C and
                // held as a raw pointer.
                wasmkit_swift_errorRelease(rawError)
                self.resetError()

                if let exception = error as? WasmKitException {
                    if handleException(exception, sp: &sp, pc: &pc, md: &md, ms: &ms) {
                        continue
                    }
                    throw exception
                }
                guard let trap = error as? Trap else {
                    throw error
                }
                // Attach backtrace if the thrown error is a trap
                throw trap.withBacktrace(Self.captureBacktrace(sp: trappingSp, store: store.value))
            }
        #endif
    }

    /// Starts the main execution loop using the token threading model.
    /// Be careful when modifying this function as it is performance-critical.
    @inline(__always)
    mutating func runTokenThreaded(sp: inout Sp, pc: inout Pc, md: inout Md, ms: inout Ms) throws {
        #if EngineStats
            var stats = StatsCollector()
            defer { stats.dump() }
        #endif
        var opcode = pc.read(OpcodeID.self)
        // The accumulators (issue 012). Token threading has no ABI to extend: they are
        // two more locals threaded through the switch as `inout` parameters, which the
        // optimizer keeps in registers exactly as it keeps `sp`/`pc`. They are dead at
        // every label, call and trap, so they start at zero and are reset on every
        // exception edge.
        var ireg: UInt64 = 0
        var freg: Double = 0
        while true {
            do {
                while true {
                    #if EngineStats
                        stats.track(opcode)
                    #endif
                    opcode = try doExecute(opcode, sp: &sp, pc: &pc, md: &md, ms: &ms, ireg: &ireg, freg: &freg)
                }
            } catch let exception as WasmKitException {
                if handleException(exception, sp: &sp, pc: &pc, md: &md, ms: &ms) {
                    opcode = pc.read(OpcodeID.self)
                    // Resumption always lands on a `catch` landing pad, i.e. a label,
                    // where the accumulator is dead by construction.
                    ireg = 0
                    freg = 0
                    continue
                }
                throw exception
            } catch let trap as Trap {
                throw trap.withBacktrace(Self.captureBacktrace(sp: sp, store: store.value))
            }
        }
    }

    /// Sets the error trap thrown during execution.
    ///
    /// - Note: This function is called by C instruction handlers at most once.
    /// It's used only when direct threading is enabled.
    /// - Parameter trap: The error trap thrown during execution.
    @_silgen_name("wasmkit_execution_state_set_error")
    mutating func setError(_ rawError: UnsafeRawPointer, sp: Sp) {
        precondition(self.trap == nil)
        self.trap = (rawError, sp)
    }

    /// Used by the debugger to resume execution after breakpoints.
    mutating func resetError() {
        self.trap = nil
    }

    @inline(__always)
    func checkStackBoundary(_ sp: Sp) throws {
        guard sp < stackEnd else { throw Trap(.callStackExhausted) }
    }

    /// Returns the new program counter and stack pointer.
    @inline(never)
    func invoke(
        function: InternalFunction,
        callerInstance: InternalInstance?,
        spAddend: VReg,
        sp: Sp, pc: Pc, md: inout Md, ms: inout Ms
    ) throws -> (Pc, Sp) {
        if function.isWasm {
            return try invokeWasmFunction(
                function: function.wasm, callerInstance: callerInstance,
                spAddend: spAddend, sp: sp, pc: pc, md: &md, ms: &ms
            )
        } else {
            try invokeHostFunction(function: function.host, sp: sp, spAddend: spAddend)
            return (pc, sp)
        }
    }

    @inline(never)
    func tailInvoke(
        function: InternalFunction,
        callerInstance: InternalInstance?,
        sp: Sp, pc: Pc, md: inout Md, ms: inout Ms
    ) throws -> (Pc, Sp) {
        if function.isWasm {
            return try tailInvokeWasmFunction(
                function: function.wasm, callerInstance: callerInstance,
                sp: sp, md: &md, ms: &ms
            )
        } else {
            try invokeHostFunction(function: function.host, sp: sp, spAddend: .zero)
            return (pc, sp)
        }
    }

    /// Executes the given wasm function while overwriting the current frame.
    ///
    /// Precondition: The frame header must be already resized to be compatible
    /// with the callee's frame header layout.
    @inline(__always)
    private func tailInvokeWasmFunction(
        function: EntityHandle<WasmFunctionEntity>,
        callerInstance: InternalInstance?,
        sp: Sp, md: inout Md, ms: inout Ms
    ) throws -> (Pc, Sp) {
        let iseq = try function.ensureCompiled(store: store)
        try checkStackBoundary(sp.advanced(by: iseq.maxStackHeight))
        sp.currentFunction = function

        initializeFrame(sp: sp, iseq: iseq)

        let calleeInstance = function.instance
        if calleeInstance != callerInstance {
            // The frame (and with it the saved PC of the *original* caller) is
            // reused, so the "same instance" promise the original call recorded
            // no longer holds: force the restore on return. Leaving the flag
            // alone when the instance does not change keeps a chain of
            // intra-module tail calls on the fast return path.
            sp.rawReturnPC |= Sp.returnPCNeedsMemoryRestore
            Execution.CurrentMemory.mayUpdateCurrentInstance(instance: calleeInstance, md: &md, ms: &ms)
        }
        return (iseq.baseAddress, sp)
    }

    /// Executes the given WebAssembly function.
    @inline(__always)
    private func invokeWasmFunction(
        function: EntityHandle<WasmFunctionEntity>,
        callerInstance: InternalInstance?,
        spAddend: VReg,
        sp: Sp, pc: Pc, md: inout Md, ms: inout Ms
    ) throws -> (Pc, Sp) {
        let iseq = try function.ensureCompiled(store: store)

        let calleeInstance = function.instance
        let switchesInstance = calleeInstance != callerInstance
        let newSp = try pushFrame(
            iseq: iseq,
            function: function,
            sp: sp,
            returnPC: pc,
            spAddend: spAddend,
            needsMemoryRestoreOnReturn: switchesInstance
        )
        if switchesInstance {
            Execution.CurrentMemory.mayUpdateCurrentInstance(instance: calleeInstance, md: &md, ms: &ms)
        }
        return (iseq.baseAddress, newSp)
    }

    /// Executes the given host function.
    ///
    /// Note that this function does not modify neither the positions of the
    /// stack pointer nor the program counter.
    @inline(never)
    private func invokeHostFunction(function: EntityHandle<HostFunctionEntity>, sp: Sp, spAddend: VReg) throws {
        try Execution.invokeHostFunction(store: store, function: function, sp: sp, spAddend: spAddend)
    }

    /// The `self`-free form of ``invokeHostFunction(function:sp:spAddend:)``.
    ///
    /// It takes `store` rather than the whole `Execution` on purpose: a handler
    /// that calls a method taking `Execution` by reference makes the optimizer
    /// materialise a 48-byte copy of it on the native stack -- unconditionally, at
    /// the top of the handler, plus a stack-protector cookie -- even when the call
    /// itself sits on a cold branch. ``Execution/callIndirect(sp:pc:md:ms:immediate:)``
    /// reaches a host callee rarely enough that it must not pay for it.
    @inline(never)
    static func invokeHostFunction(
        store: StoreRef, function: EntityHandle<HostFunctionEntity>, sp: Sp, spAddend: VReg
    ) throws {
        let resolvedType = store.value.engine.resolveType(function.type)
        let layout = FrameHeaderLayout(type: resolvedType)
        // A Wasm function's frame header is checked when the function is
        // translated; a host function is never translated, so check it here.
        try FrameHeaderLayout.checkFitsVRegRange(layout.size)
        let parameters = resolvedType.parameters.enumerated().map { (i, type) in
            sp.loadValue(at: spAddend + layout.paramReg(i), type: type)
        }
        let instance = sp.currentInstance.unsafelyUnwrapped
        let caller = Caller(
            instanceHandle: instance,
            store: store.value,
            sp: sp
        )
        let results = try function.implementation(caller, Array(parameters))
        guard resolvedType.results.count == results.count else {
            throw Trap(.resultTypesMismatch(expected: resolvedType.results, got: results))
        }
        for (expected, value) in zip(resolvedType.results, results) {
            do {
                try value.checkType(expected)
            } catch {
                throw Trap(.resultTypesMismatch(expected: resolvedType.results, got: results))
            }
        }
        for (index, result) in results.enumerated() {
            sp.storeValue(result, at: spAddend + layout.returnReg(index), type: resolvedType.results[index])
        }
    }
}
