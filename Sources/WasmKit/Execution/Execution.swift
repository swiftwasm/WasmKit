import _CWasmKit

/// An execution state of an invocation of exported function.
///
/// Each new invocation through exported function has a separate ``Execution``
/// even though the invocation happens during another invocation.
struct Execution: ~Copyable {
    /// The reference to the ``Store`` associated with the execution.
    let store: StoreRef

    /// The end of the VM stack space.
    let stackEnd: UnsafeMutablePointer<StackSlot>
    /// The lowest machine stack address native code of precompiled functions may reach, or 0
    /// before the first of them runs. See ``AOTContext/isStackExhausted(frameSize:)``.
    var aotNativeStackLimit: UInt = 0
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
    /// the given ``Store`` instance, running on the given stack.
    static func with<T>(
        store: StoreRef,
        stack: inout ExecutionStack,
        body: (inout Execution, Sp) throws -> T
    ) rethrows -> T {
        var context = Execution(store: store, stackEnd: stack.slots.advanced(by: stack.count))
        return try body(&context, stack.slots)
    }

    /// An execution state for a nested activation on a stack that an outer activation is
    /// already using; see ``AOTContext``.
    static func nested(store: StoreRef, stackEnd: UnsafeMutablePointer<StackSlot>) -> Execution {
        Execution(store: store, stackEnd: stackEnd)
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

    /// Lays the callee's frame-initialisation image (the locals' default values
    /// followed by the constant pool) over the new frame's local/constant area.
    ///
    /// The image is one contiguous buffer built at translation time, so this is a
    /// single copy rather than a `memset` of the locals plus a `memcpy` of the
    /// pool -- and small images are copied inline. That matters more than it
    /// looks: even though the images are tiny for some trivial functions, a libc call
    /// costs several times the copy itself.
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
            if count > 16 {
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

    /// Copies two slots as one 16-byte unit, so this lowers to a single vector
    /// load/store pair -- `ldr q`/`str q` on arm64, `movups` on x86-64 -- rather
    /// than two scalar ones.
    @inline(__always)
    private static func copyPair(
        _ dst: UnsafeMutablePointer<UntypedValue>, _ src: UnsafePointer<UntypedValue>, _ o: Int
    ) {
        let bytes = UnsafeRawPointer(src + o).loadUnaligned(as: SIMD2<UInt64>.self)
        UnsafeMutableRawPointer(dst + o).storeBytes(of: bytes, as: SIMD2<UInt64>.self)
    }

    @inline(__always)
    private static func copy4(
        _ dst: UnsafeMutablePointer<UntypedValue>, _ src: UnsafePointer<UntypedValue>, _ o: Int
    ) {
        copyPair(dst, src, o)
        copyPair(dst, src, o + 2)
    }

    @inline(__always)
    private static func copy8(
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

    /// An `f32` slot as the pair it holds: the value and the slot's zero high
    /// half, which reads as `+0.0`. Only operations that map `+0.0` to `+0.0`
    /// may write through it, so that the high half stays zero.
    subscript<R: ShiftedVReg>(f32x2 index: R) -> SIMD2<Float32> {
        get { return unsafeBitCast(read(shifted: index) as UInt64, to: SIMD2<Float32>.self) }
        nonmutating set { write(shifted: index, UntypedValue(storage: unsafeBitCast(newValue, to: UInt64.self))) }
    }

    /// An `i32` slot as the pair it holds, for the `i32 -> f32` conversions.
    subscript<R: ShiftedVReg>(i32x2 index: R) -> SIMD2<UInt32> {
        get { return unsafeBitCast(read(shifted: index) as UInt64, to: SIMD2<UInt32>.self) }
    }

    /// An `f32` written together with an explicit zero high half.
    subscript<R: ShiftedVReg>(f32v index: R) -> Float32 {
        get { return Float32(bitPattern: read(shifted: index)) }
        nonmutating set {
            write(shifted: index, UntypedValue(storage: unsafeBitCast(SIMD2<UInt32>(newValue.bitPattern, 0), to: UInt64.self)))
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
/// Lays out the root frame, runs the guest and reads its results back.
private func runRoot(
    _ stack: inout Execution,
    sp: Sp,
    store: StoreRef,
    handle: InternalFunction,
    type: FunctionType,
    arguments: [Value]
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

    #if Interpreter
        try withUnsafeTemporaryAllocation(of: CodeSlot.self, capacity: 2) { rootISeq in
            rootISeq[0] = Instruction.endOfExecution(.init()).headSlot(
                threadingModel: store.value.engine.configuration.threadingModel
            )
            try stack.execute(
                sp: sp,
                pc: rootISeq.baseAddress!,
                handle: handle,
                type: type
            )
        }
    #else
        // Without the interpreter the callee can only be precompiled native code, which runs
        // directly on a frame laid out right above the root one.
        try stack.enterNativeRoot(handle.wasm, sp: sp.advanced(by: layout.size), caller: sp)
    #endif
    return type.results.enumerated().map { (i, resultType) in
        let reg = VReg(slotIndex: layout.size) + layout.returnReg(i)
        return sp.loadValue(at: reg, type: resultType)
    }
}

func executeWasm(
    store: Store,
    function handle: InternalFunction,
    type: FunctionType,
    arguments: [Value]
) throws -> [Value] {
    var stack = ExecutionStack(engine: store.engine)
    return try executeWasm(
        store: store, function: handle, type: type, arguments: arguments, stack: &stack)
}

/// As above, on a stack the caller owns and can use again.
func executeWasm(
    store: Store,
    function handle: InternalFunction,
    type: FunctionType,
    arguments: [Value],
    stack executionStack: inout ExecutionStack
) throws -> [Value] {
    // NOTE: `store` variable must not outlive this function
    let store = StoreRef(store)
    return try Execution.with(store: store, stack: &executionStack) { (stack, sp) in
        try runRoot(&stack, sp: sp, store: store, handle: handle, type: type, arguments: arguments)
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

    #if Interpreter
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

    /// Thrown by `returnToNative` to end an activation native code started.
    ///
    /// Allocated once, so that ending the activation allocates nothing, and recognized by
    /// identity in `runDirectThreaded` before any cast.
    struct ReturnToNative: Error {}
    static let returnToNative: any Error & Sendable = ReturnToNative()
    static let returnToNativeBits = UInt(bitPattern: unsafeBitCast(returnToNative, to: UnsafeRawPointer.self))

    /// Runs `handle` for native code of a precompiled function, with the arguments already in
    /// the frame at `sp`, whose header is `spAddend` long; see ``AOTContext``.
    mutating func executeNested(sp: Sp, pc: Pc, handle: InternalFunction, spAddend: VReg) throws {
        var sp: Sp = sp
        var md: Md = nil
        var ms: Ms = 0
        var pc = pc
        (pc, sp) = try invoke(function: handle, callerInstance: nil, spAddend: spAddend, sp: sp, pc: pc, md: &md, ms: &ms)
        do {
            switch self.store.value.engine.configuration.threadingModel {
            case .direct:
                try runDirectThreaded(sp: sp, pc: pc, md: md, ms: ms)
            case .token:
                try runTokenThreaded(sp: &sp, pc: &pc, md: &md, ms: &ms)
            }
        } catch is ReturnToNative {
            return
        }
    }

    /// Starts the main execution loop using the direct threading model.
    @inline(never)
    mutating func runDirectThreaded(
        sp: Sp, pc: Pc, md: Md, ms: Ms
    ) throws {
        // The handlers are reached through one of Swift's calling conventions,
        // which Clang offers for these architectures only. This list is the
        // Swift-side spelling of WASMKIT_USE_DIRECT_THREADED_CODE in Platform.h,
        // which decides whether the C names used below exist at all; a target
        // missing from the C side but present here fails to compile.
        #if !(arch(i386) || arch(x86_64) || arch(arm) || arch(arm64) || arch(arm64_32))
            fatalError("Direct threading is not supported on this platform")
        #else
            var sp = sp
            var pc = pc
            var md = md
            var ms = ms
            #if !$Embedded
                let shouldUseMprotectTrapGuards = store.value.engine.configuration.memoryBoundsChecking == .mprotect
                let storeValue = store.value
            #endif
            while true {
                let handler = pc.read(wasmkit_tc_exec.self)
                try withUnsafeMutablePointer(to: &self) { execution in
                    // The mprotect guards are unavailable where there is no
                    // operating system to take the signal, and bounds checking
                    // there is always the software kind, so this arm is dead.
                    #if !$Embedded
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
                    #else
                        wasmkit_tc_start(handler, sp, pc, md, ms, execution)
                    #endif
                }
                guard let (rawError, trappingSp) = self.trap else { return }
                if UInt(bitPattern: rawError) == Self.returnToNativeBits {
                    // A nested activation native code started has returned; see `returnToNative`.
                    wasmkit_swift_errorRelease(rawError)
                    self.resetError()
                    return
                }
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
        while true {
            do {
                while true {
                    #if EngineStats
                        stats.track(opcode)
                    #endif
                    opcode = try doExecute(opcode, sp: &sp, pc: &pc, md: &md, ms: &ms)
                }
            } catch let exception as WasmKitException {
                if handleException(exception, sp: &sp, pc: &pc, md: &md, ms: &ms) {
                    opcode = pc.read(OpcodeID.self)
                    continue
                }
                throw exception
            } catch let trap as Trap {
                throw trap.withBacktrace(Self.captureBacktrace(sp: sp, store: store.value))
            }
        }
    }
    #endif  // Interpreter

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
    #if Interpreter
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
            // A host function may re-enter the guest and grow the caller's
            // default memory. A malloc-backed memory moves when it grows, so the
            // cached base and bound would otherwise be left dangling.
            if let instance = sp.currentInstance {
                CurrentMemory.mayUpdateCurrentInstance(instance: instance, md: &md, ms: &ms)
            }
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
            if let instance = sp.currentInstance {
                CurrentMemory.mayUpdateCurrentInstance(instance: instance, md: &md, ms: &ms)
            }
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
    #endif  // Interpreter

    /// Executes the given host function.
    ///
    /// Note that this function does not modify neither the positions of the
    /// stack pointer nor the program counter.
    @inline(never)
    func invokeHostFunction(
        function: EntityHandle<HostFunctionEntity>, sp: Sp, spAddend: VReg
    ) throws {
        let parameterTypes = function.parameterTypes
        let resultTypes = function.resultTypes
        let layout = function.layout
        // A Wasm function's frame header is checked when the function is
        // translated; a host function is never translated, so check it here.
        try FrameHeaderLayout.checkFitsVRegRange(layout.size)
        // Built at exact capacity rather than through `enumerated().map`.
        // That map has no count to reserve from -- `EnumeratedSequence` is a
        // Sequence, not a Collection -- so it grew the array by appending and
        // reallocated as it went, on every call a guest made into the host.
        // For a drawing-heavy cart that is thousands of calls a frame, and the
        // reallocation was most of what they cost.
        let instance = self.currentInstance(sp: sp)
        let caller = Caller(
            instanceHandle: instance,
            store: store.value,
            sp: sp
        )

        // Both buffers are on the stack, so a call into the host allocates
        // nothing. A host function written against the array-based API is
        // wrapped when it is created, so there is only this one shape here.
        let implementation = function.implementation
        try withUnsafeTemporaryAllocation(of: Value.self, capacity: parameterTypes.count) {
            parameters throws -> Void in
            for index in 0..<parameterTypes.count {
                parameters.initializeElement(
                    at: index,
                    to: sp.loadValue(
                        at: spAddend + layout.paramReg(index), type: parameterTypes[index]))
            }
            defer { parameters.deinitialize() }

            // Most host functions return nothing -- every drawing call a
            // fantasy console offers, for one -- so the result buffer and the
            // store-back loop are skipped rather than run empty.
            if resultTypes.isEmpty {
                return try implementation(
                    caller, UnsafeBufferPointer(parameters), .init(start: nil, count: 0))
            }
            return try withUnsafeTemporaryAllocation(of: Value.self, capacity: resultTypes.count) {
                results throws -> Void in
                for index in 0..<resultTypes.count {
                    results.initializeElement(at: index, to: .i32(0))
                }
                defer { results.deinitialize() }
                try implementation(caller, UnsafeBufferPointer(parameters), results)
                for index in 0..<resultTypes.count {
                    sp.storeValue(
                        results[index], at: spAddend + layout.returnReg(index),
                        type: resultTypes[index])
                }
            }
        }
    }
}
