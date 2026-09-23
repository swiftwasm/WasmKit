import _CWasmKit
import WasmTypes

/// A view of a frame's slots, for native code to read arguments from and write results to.
///
/// Slot offsets are computed by the generator from the function type, the same way
/// ``FrameHeaderLayout`` lays them out for the interpreter.
@_spi(AOT)
public struct AOTFrame {
    @usableFromInline
    let base: UnsafeMutablePointer<UInt64>

    @usableFromInline
    init(base: UnsafeMutablePointer<UInt64>) {
        self.base = base
    }

    /// The raw 64-bit contents of the slot at `offset` from the frame's base.
    @inlinable
    public subscript(offset: Int) -> UInt64 {
        @inline(__always) get { base[offset] }
        @inline(__always) nonmutating set { base[offset] = newValue }
    }
}

/// The base address and byte size of an instance's memory 0, as native code sees it.
///
/// Native code keeps a copy in a local and refreshes it with ``AOTContext/memory`` after
/// every call and `memory.grow`, the points at which the memory may have moved or grown.
@_spi(AOT)
public struct AOTMemory {
    public let base: UnsafeMutableRawPointer?
    public let size: UInt64

    @inlinable
    public init(base: UnsafeMutableRawPointer?, size: UInt64) {
        self.base = base
        self.size = size
    }

    /// Loads a `T` from `address + offset`, trapping when any of its bytes is out of bounds.
    ///
    /// The effective address is computed in 64 bits, where a 32-bit address plus a 32-bit
    /// offset cannot wrap, so this is also right on 32-bit hosts.
    @inlinable @inline(__always)
    public func load<T: FixedWidthInteger & BitwiseCopyable>(
        _ address: UInt32, offset: UInt64, as type: T.Type
    ) throws -> T {
        let effective = UInt64(address) &+ offset
        guard _fastPath(effective &+ UInt64(MemoryLayout<T>.size) <= size) else {
            throw AOTOps.memoryOutOfBounds()
        }
        return base.unsafelyUnwrapped.loadUnaligned(fromByteOffset: Int(truncatingIfNeeded: effective), as: T.self)
    }

    /// Loads a `T` from `address + offset` without a software bounds check.
    ///
    /// Only emitted for code generated with `--guarded-memory`, which only loads into an engine
    /// whose linear memory is a 4 GiB reservation followed by a guard region of at least
    /// ``AOTGuardedMemory/offsetLimit`` bytes (see `AOTGuardedMemory`). A 32-bit address plus the
    /// static offset the generator allows here always lands inside that reservation, so an access
    /// out of the guest's memory reaches unmapped pages and faults; the trap guard turns the fault
    /// into `memoryOutOfBounds`, which is the same trap the checked form throws.
    @inlinable @inline(__always)
    public func loadGuarded<T: FixedWidthInteger & BitwiseCopyable>(
        _ address: UInt32, offset: UInt64, as type: T.Type
    ) -> T {
        let effective = UInt64(address) &+ offset
        return base.unsafelyUnwrapped.loadUnaligned(fromByteOffset: Int(truncatingIfNeeded: effective), as: T.self)
    }

    /// Stores `value` at `address + offset` without a software bounds check; see
    /// ``loadGuarded(_:offset:as:)``.
    @inlinable @inline(__always)
    public func storeGuarded<T: FixedWidthInteger & BitwiseCopyable>(
        _ address: UInt32, offset: UInt64, _ value: T
    ) {
        let effective = UInt64(address) &+ offset
        base.unsafelyUnwrapped.storeBytes(of: value, toByteOffset: Int(truncatingIfNeeded: effective), as: T.self)
    }

    /// Stores `value` at `address + offset`, trapping when any of its bytes is out of bounds.
    @inlinable @inline(__always)
    public func store<T: FixedWidthInteger & BitwiseCopyable>(
        _ address: UInt32, offset: UInt64, _ value: T
    ) throws {
        let effective = UInt64(address) &+ offset
        guard _fastPath(effective &+ UInt64(MemoryLayout<T>.size) <= size) else {
            throw AOTOps.memoryOutOfBounds()
        }
        base.unsafelyUnwrapped.storeBytes(of: value, toByteOffset: Int(truncatingIfNeeded: effective), as: T.self)
    }
}

extension AOTMemory {
    /// Loads the 16 bytes of a `v128` from `address + offset`, trapping when any of them is out
    /// of bounds.
    @inlinable @inline(__always)
    public func loadVector(_ address: UInt32, offset: UInt64) throws -> AOTVector {
        let effective = UInt64(address) &+ offset
        guard _fastPath(effective &+ 16 <= size) else {
            throw AOTOps.memoryOutOfBounds()
        }
        return loadVectorUnchecked(at: Int(truncatingIfNeeded: effective))
    }

    /// Stores the 16 bytes of a `v128` at `address + offset`, trapping when any of them is out of
    /// bounds.
    @inlinable @inline(__always)
    public func storeVector(_ address: UInt32, offset: UInt64, _ value: AOTVector) throws {
        let effective = UInt64(address) &+ offset
        guard _fastPath(effective &+ 16 <= size) else {
            throw AOTOps.memoryOutOfBounds()
        }
        storeVectorUnchecked(at: Int(truncatingIfNeeded: effective), value)
    }

    /// Loads a `v128` without a software bounds check; see ``loadGuarded(_:offset:as:)``.
    @inlinable @inline(__always)
    public func loadVectorGuarded(_ address: UInt32, offset: UInt64) -> AOTVector {
        loadVectorUnchecked(at: Int(truncatingIfNeeded: UInt64(address) &+ offset))
    }

    /// Stores a `v128` without a software bounds check; see ``loadGuarded(_:offset:as:)``.
    @inlinable @inline(__always)
    public func storeVectorGuarded(_ address: UInt32, offset: UInt64, _ value: AOTVector) {
        storeVectorUnchecked(at: Int(truncatingIfNeeded: UInt64(address) &+ offset), value)
    }

    /// The two words at `byteOffset`, which a guest's memory need not have aligned.
    @inlinable @inline(__always)
    func loadVectorUnchecked(at byteOffset: Int) -> AOTVector {
        let base = base.unsafelyUnwrapped
        return AOTVector(
            lo: base.loadUnaligned(fromByteOffset: byteOffset, as: UInt64.self),
            hi: base.loadUnaligned(fromByteOffset: byteOffset + 8, as: UInt64.self)
        )
    }

    @inlinable @inline(__always)
    func storeVectorUnchecked(at byteOffset: Int, _ value: AOTVector) {
        let base = base.unsafelyUnwrapped
        base.storeBytes(of: value.lo, toByteOffset: byteOffset, as: UInt64.self)
        base.storeBytes(of: value.hi, toByteOffset: byteOffset + 8, as: UInt64.self)
    }
}

/// The state a native body needs, set up by the `callNative` instruction that entered it.
///
/// All fields have public types so that the inlinable accessors below can reach them from the
/// generated code's module.
@usableFromInline
struct AOTContextStorage {
    @usableFromInline var memoryBase: UnsafeMutableRawPointer?
    @usableFromInline var memorySize: UInt64
    /// The address of the low 64 bits of each global of the instance.
    @usableFromInline let globals: UnsafeMutablePointer<UnsafeMutablePointer<UInt64>>?
    /// Native code traps once the machine stack grows past this address.
    @usableFromInline let nativeStackLimit: UInt
    /// The store's remaining fuel, which code generated with `--fuel` charges.
    @usableFromInline let fuel: UnsafeMutablePointer<UInt64>
    /// `InternalInstance` of the running function.
    let instanceBits: Int
    let store: StoreRef
    /// The frame of the `callNative` instruction; nested activations start right above it.
    let frame: Sp
    let stackEnd: UnsafeMutablePointer<StackSlot>
}

/// The context native code runs in: its instance's memory and globals, and the way to call
/// anything that is not native code of the same instance.
@_spi(AOT)
public struct AOTContext {
    @usableFromInline
    let storage: UnsafeMutablePointer<AOTContextStorage>

    init(storage: UnsafeMutablePointer<AOTContextStorage>) {
        self.storage = storage
    }

    var instance: InternalInstance {
        InternalInstance(bitPattern: UInt(bitPattern: storage.pointee.instanceBits)).unsafelyUnwrapped
    }

    /// Memory 0 of the instance as it is now.
    @inlinable
    public var memory: AOTMemory {
        @inline(__always) get { AOTMemory(base: storage.pointee.memoryBase, size: storage.pointee.memorySize) }
    }

    /// The storage of global `index` (not `v128`), holding the value as a 64-bit slot does.
    @inlinable @inline(__always)
    public func global(_ index: Int) -> UnsafeMutablePointer<UInt64> {
        storage.pointee.globals.unsafelyUnwrapped[index]
    }

    /// The value of `v128` global `index`.
    ///
    /// A `v128` global's storage is a `V128Storage`, whose `lo` is the word the address table
    /// points at and whose `hi` is the word after it.
    @inlinable @inline(__always)
    public func globalVector(_ index: Int) -> AOTVector {
        let storage = global(index)
        return AOTVector(lo: storage[0], hi: storage[1])
    }

    /// Assigns `v128` global `index`; see ``globalVector(_:)``.
    @inlinable @inline(__always)
    public func setGlobalVector(_ index: Int, _ value: AOTVector) {
        let storage = global(index)
        storage[0] = value.lo
        storage[1] = value.hi
    }

    /// Whether a frame of up to `frameSize` bytes would reach past the machine stack native code
    /// may use.
    ///
    /// Checked on entry to every native function, so that runaway recursion raises
    /// `call stack exhausted` as the interpreter does instead of overflowing the thread's stack.
    /// The frame is already allocated when the check runs, and a large one could reach past the
    /// guard page below the stack before touching it, so the check accounts for the whole of it.
    @inlinable
    public func isStackExhausted(frameSize: UInt) -> Bool {
        // One compare: the limit is a stack address far from both ends of the address space, so
        // adding a frame size to it cannot wrap.
        return wasmkit_frame_address() < storage.pointee.nativeStackLimit &+ frameSize
    }

    /// Charges `cost` units of fuel for the region about to run, as the interpreter's
    /// `consumeFuel` does: all or nothing, so a budget topped up afterwards can retry it.
    @inlinable @inline(__always)
    public func consumeFuel(_ cost: UInt64) throws {
        let fuel = storage.pointee.fuel
        let (remaining, underflow) = fuel.pointee.subtractingReportingOverflow(cost)
        if _slowPath(underflow) {
            throw AOTOps.outOfFuel()
        }
        fuel.pointee = remaining
    }

    /// What the interpreter's `chargeBytesCopied` charges for bulk work, when fuel is metered.
    private func chargeBytesCopied(_ bytes: UInt64) throws {
        let store = storage.pointee.store.value
        guard store.isFuelMetered else { return }
        let fuel = storage.pointee.fuel
        let (remaining, underflow) = fuel.pointee.subtractingReportingOverflow(bytes / 64)
        if _slowPath(underflow) {
            throw Trap(.outOfFuel)
        }
        fuel.pointee = remaining
    }

    private func chargeElementsCopied(_ count: UInt64) throws {
        let (bytes, overflow) = count.multipliedReportingOverflow(by: UInt64(MemoryLayout<Reference>.stride))
        try chargeBytesCopied(overflow ? .max : bytes)
    }

    // MARK: - Calls out of native code

    /// Calls function `index` of the instance, which is not native code of this instance.
    ///
    /// - Parameters:
    ///   - frameHeaderSize: the size in slots of the callee's frame header, which
    ///     ``FrameHeaderLayout`` derives from its type; the generator passes it so that the call
    ///     does not have to.
    ///   - writeArguments: writes the arguments into the callee's parameter slots, at the
    ///     offsets ``FrameHeaderLayout`` gives the parameters.
    /// - Returns: the frame to read the results from, at the offsets of the results.
    public func call(_ index: Int, frameHeaderSize: Int, _ writeArguments: (AOTFrame) -> Void) throws -> AOTFrame {
        let function = instance.functions[index]
        return try invoke(function, frameHeaderSize: frameHeaderSize, writeArguments)
    }

    /// Calls the function a table element or reference resolved to.
    public func call(_ function: AOTFunctionReference, frameHeaderSize: Int, _ writeArguments: (AOTFrame) -> Void) throws -> AOTFrame {
        try invoke(InternalFunction(bitPattern: function.bits), frameHeaderSize: frameHeaderSize, writeArguments)
    }

    /// Resolves element `element` of table `table` for `call_indirect` with type `typeIndex`,
    /// raising the same traps as the interpreter.
    public func resolveIndirect(table: Int, typeIndex: Int, element: UInt64) throws -> AOTFunctionReference {
        let instance = self.instance
        let table = instance.tables[table]
        guard let elementIndex = Int(exactly: element), elementIndex < table.elementCount else {
            throw Trap(.tableOutOfBounds(Int(clamping: element)))
        }
        let rawBitPattern = table.rawElement(at: elementIndex)
        guard rawBitPattern != 0 else {
            throw Trap(.indirectCallToNull(elementIndex))
        }
        let function = InternalFunction(bitPattern: rawBitPattern)
        let expectedType = instance.withValue { $0.typeIDs[typeIndex] }
        guard function.type == expectedType else {
            let engine = storage.pointee.store.value.engine
            throw Trap(.typeMismatchCall(actual: engine.resolveType(function.type), expected: engine.resolveType(expectedType)))
        }
        return AOTFunctionReference(bits: rawBitPattern)
    }

    /// The index of `function` when it is native code of this instance, which the caller can
    /// then call directly; `-1` otherwise.
    public func precompiledIndex(of function: AOTFunctionReference) -> Int {
        let function = InternalFunction(bitPattern: function.bits)
        guard function.isWasm else { return -1 }
        let entity = function.wasm
        guard entity.instance == instance, entity.hasNativeEntry else { return -1 }
        return Int(entity.index)
    }

    private func invoke(_ function: InternalFunction, frameHeaderSize: Int, _ writeArguments: (AOTFrame) -> Void) throws -> AOTFrame {
        let storage = self.storage.pointee
        let store = storage.store
        // The nested activation's root frame starts right above the `callNative` frame, whose
        // body has no locals or temporaries, and lays the callee's header right above that, the
        // way `executeWasm` does at the bottom of a fresh stack.
        let rootSp = storage.frame.advanced(by: FrameHeaderLayout.numberOfSavingSlots)
        guard rootSp.advanced(by: frameHeaderSize) < storage.stackEnd else {
            throw Trap(.callStackExhausted)
        }
        let arguments = AOTFrame(base: rootSp)
        writeArguments(arguments)
        if function.isWasm {
            // Link the root frame to the caller's frame so that a backtrace taken in the callee
            // continues into the native function's callers.
            rootSp.previousSP = storage.frame
            rootSp.returnPC = storage.frame.currentFunction?.code.compiledBaseAddress
            rootSp.currentFunction = nil
            // A separate `Execution`, as for a call from the host: its exception handlers are
            // its own, so an exception escaping the callee propagates as a Swift error through
            // the native frames instead of resuming an outer frame underneath them.
            var execution = Execution.nested(store: store, stackEnd: storage.stackEnd)
            execution.aotNativeStackLimit = storage.nativeStackLimit
            let callee = function.wasm
            #if Interpreter
                if !callee.hasNativeEntry {
                    let returnToNative = store.value.allocator.aotReturnToNative(
                        threadingModel: store.value.engine.configuration.threadingModel)
                    try execution.executeNested(
                        sp: rootSp, pc: returnToNative, handle: function, spAddend: VReg(slotIndex: frameHeaderSize))
                    refreshMemory()
                    return arguments
                }
            #endif
            // Native code of another instance, which runs directly on a frame right above.
            try execution.enterNative(callee, sp: rootSp.advanced(by: frameHeaderSize), caller: rootSp)
        } else {
            // A host function runs on the caller's frame; the caller is the native function.
            let execution = Execution.nested(store: store, stackEnd: storage.stackEnd)
            let spAddend = VReg(slotIndex: rootSp - storage.frame + frameHeaderSize)
            try execution.invokeHostFunction(function: function.host, sp: storage.frame, spAddend: spAddend)
        }
        refreshMemory()
        return arguments
    }

    // MARK: - Memory

    /// Re-reads memory 0's base and size, which a call or `memory.grow` may have changed.
    ///
    /// Also points the trap guard back at this instance's memory: a call that ran code of another
    /// instance left the guard watching that instance's reservation, and guarded accesses in the
    /// code about to resume need faults in this one recognised (see
    /// ``AOTMemory/loadGuarded(_:offset:as:)``).
    func refreshMemory() {
        let memories = instance.memories
        guard let memory = memories.first else { return }
        memory.withValue { memory in
            storage.pointee.memoryBase = memory.baseAddress
            storage.pointee.memorySize = UInt64(memory.boundsCheckLimit)
            wasmkit_trap_guard_set_current_memory(memory.baseAddress, memory.trapGuardReservationSize)
        }
    }

    /// `memory.size` of memory 0, in pages.
    public func memorySize() -> UInt32 {
        instance.memories[0].withValue { UInt32($0.byteCount / MemoryEntity.pageSize) }
    }

    /// `memory.grow` of memory 0: the previous size in pages, or `-1` when the memory could not
    /// grow.
    public func memoryGrow(_ delta: UInt32) throws -> UInt32 {
        let memory = instance.memories[0]
        let resourceLimiter = storage.pointee.store.value.resourceLimiter
        let oldPageCount = try memory.withValue { memory in
            try memory.grow(by: Int(delta), resourceLimiter: resourceLimiter)
        }
        refreshMemory()
        // Charged only for growth that happened, as the interpreter does.
        if oldPageCount.i32 != UInt32(bitPattern: -1) {
            try chargeBytesCopied(UInt64(delta) * UInt64(MemoryEntity.pageSize))
        }
        return oldPageCount.i32
    }

    // The bulk memory instructions on memory 0, which native code only compiles for a 32-bit
    // memory. Each does what the interpreter's handler of the same name does.

    /// `memory.fill`.
    public func memoryFill(destination: UInt32, value: UInt32, count: UInt32) throws {
        try instance.memories[0].withValue { memory in
            try memory.fill(offset: Int(destination), value: UInt8(truncatingIfNeeded: value), count: Int(count))
        }
        try chargeBytesCopied(UInt64(count))
    }

    /// `memory.copy`.
    public func memoryCopy(destination: UInt32, source: UInt32, count: UInt32) throws {
        try instance.memories[0].withValue { memory in
            try memory.copy(from: UInt64(source), to: UInt64(destination), count: UInt64(count))
        }
        try chargeBytesCopied(UInt64(count))
    }

    /// `memory.init`.
    public func memoryInit(segment: Int, destination: UInt32, source: UInt32, count: UInt32) throws {
        let instance = self.instance
        // Read before opening the memory's access; see the interpreter's `memoryInit`.
        let bytes = instance.dataSegments[segment].data
        try instance.memories[0].withValue { memory in
            try memory.initialize(bytes, from: source, to: UInt64(destination), count: count)
        }
        try chargeBytesCopied(UInt64(count))
    }

    /// `data.drop`.
    public func dataDrop(segment: Int) {
        instance.dataSegments[segment].withValue { $0.drop() }
    }

    /// `ref.func`: the reference to function `index`, as a 64-bit slot holds it.
    public func refFunc(_ index: Int) -> UInt64 {
        UntypedValue(.ref(.function(from: instance.functions[index]))).storage
    }

    // The table instructions, which native code only compiles for 32-bit tables. References are
    // passed as a 64-bit slot holds them. Each does what the interpreter's handler does.

    private func table(_ index: Int, element: UInt32) throws -> InternalTable {
        let table = instance.tables[index]
        guard Int(element) < table.elementCount else {
            throw Trap(.tableOutOfBounds(Int(element)))
        }
        return table
    }

    /// `table.get`.
    public func tableGet(_ table: Int, _ element: UInt32) throws -> UInt64 {
        let table = try self.table(table, element: element)
        return UntypedValue(.ref(table.reference(at: Int(element)))).storage
    }

    /// `table.set`.
    public func tableSet(_ table: Int, _ element: UInt32, _ value: UInt64) throws {
        let table = try self.table(table, element: element)
        let reference = UntypedValue(storage: value).asReference(table.tableType.elementType)
        table.withValue { $0.elements[Int(element)] = TableEntity.rawValue(reference) }
    }

    /// `table.size`.
    public func tableSize(_ table: Int) -> UInt32 {
        UInt32(instance.tables[table].elementCount)
    }

    /// `table.grow`: the previous size, or `-1` when the table could not grow.
    public func tableGrow(_ table: Int, _ value: UInt64, _ delta: UInt32) throws -> UInt32 {
        let table = instance.tables[table]
        let reference = UntypedValue(storage: value).asReference(table.tableType.elementType)
        let oldSize = table.elementCount
        let resourceLimiter = storage.pointee.store.value.resourceLimiter
        guard try table.withValue({ try $0.grow(by: UInt64(delta), value: reference, resourceLimiter: resourceLimiter) }) else {
            return UInt32(bitPattern: -1)
        }
        try chargeElementsCopied(UInt64(delta))
        return UInt32(oldSize)
    }

    /// `table.fill`.
    public func tableFill(_ table: Int, destination: UInt32, value: UInt64, count: UInt32) throws {
        let table = instance.tables[table]
        let reference = UntypedValue(storage: value).asReference(table.tableType.elementType)
        try table.withValue { try $0.fill(repeating: reference, from: Int(destination), count: Int(count)) }
        try chargeElementsCopied(UInt64(count))
    }

    /// `table.copy`.
    public func tableCopy(destinationTable: Int, sourceTable: Int, destination: UInt32, source: UInt32, count: UInt32) throws {
        let tables = instance.tables
        try tables[destinationTable].copy(tables[sourceTable], from: Int(source), to: Int(destination), count: Int(count))
        try chargeElementsCopied(UInt64(count))
    }

    /// `table.init`.
    public func tableInit(_ table: Int, segment: Int, destination: UInt32, source: UInt32, count: UInt32) throws {
        let instance = self.instance
        let segment = instance.elementSegments[segment]
        try instance.tables[table].withValue {
            try $0.initialize(segment, from: Int(source), to: Int(destination), count: Int(count))
        }
        try chargeElementsCopied(UInt64(count))
    }

    /// `elem.drop`.
    public func elemDrop(segment: Int) {
        instance.elementSegments[segment].withValue { $0.drop() }
    }
}

/// A function a table element or a reference designates, as native code handles it.
@_spi(AOT)
public struct AOTFunctionReference {
    let bits: Int
}

extension Execution {
    /// Runs the precompiled body of `function`, whose frame is `sp`, with its memory 0 at
    /// `memoryBase` and `memorySize` bytes long.
    mutating func runNative(
        _ function: EntityHandle<WasmFunctionEntity>, entry: AOTEntry, sp: Sp, memoryBase: Md, memorySize: Ms
    ) throws {
        let instance = function.instance
        if aotNativeStackLimit == 0 {
            aotNativeStackLimit = Self.nativeStackLimit(budget: store.value.engine.configuration.nativeStackBudget)
        }
        var storage = AOTContextStorage(
            memoryBase: memoryBase,
            memorySize: UInt64(memorySize),
            globals: instance.aotGlobals,
            nativeStackLimit: aotNativeStackLimit,
            fuel: store.value.remainingFuel.address,
            instanceBits: instance.bitPattern,
            store: store,
            frame: sp,
            stackEnd: stackEnd
        )
        try withUnsafeMutablePointer(to: &storage) { storage in
            try entry(AOTContext(storage: storage), AOTFrame(base: sp))
        }
    }

    /// Enters native code from the host with the trap guard armed, so that an out-of-bounds
    /// access in code generated with `--guarded-memory` raises a trap instead of faulting.
    ///
    /// Only the root of an execution needs this. Everywhere else native code runs inside the
    /// guard the interpreter arms around its dispatch, and a nested activation of either tier
    /// keeps it pointing at the right memory (see `AOTContext.refreshMemory`).
    mutating func enterNativeRoot(_ function: EntityHandle<WasmFunctionEntity>, sp: Sp, caller: Sp) throws {
        #if !$Embedded
            if store.value.engine.configuration.memoryBoundsChecking == .mprotect {
                var error: Error?
                let trapped = withUnsafeMutablePointer(to: &self) { execution in
                    var context = NativeRootContext(
                        execution: execution, function: function, sp: sp, caller: caller)
                    return withUnsafeMutablePointer(to: &context) { context in
                        let trapped = wasmkit_trap_guard_run(
                            wasmkitAOTNativeRootEntry, UnsafeMutableRawPointer(context))
                        error = context.pointee.error
                        return trapped
                    }
                }
                if trapped { throw Trap(.memoryOutOfBounds) }
                if let error { throw error }
                return
            }
        #endif
        try enterNative(function, sp: sp, caller: caller)
    }

    /// Runs the precompiled body of `function` on a frame at `sp` whose arguments are in place,
    /// without the interpreter: for a call from the host or from native code of another instance.
    mutating func enterNative(_ function: EntityHandle<WasmFunctionEntity>, sp: Sp, caller: Sp) throws {
        guard let entry = function.nativeEntry else {
            throw WasmKitError(
                "function \(function.index) has no precompiled code, and WasmKit was built without the Interpreter trait to run it"
            )
        }
        sp.previousSP = caller
        sp.currentFunction = function
        var md: Md = nil
        var ms: Ms = 0
        CurrentMemory.mayUpdateCurrentInstance(instance: function.instance, md: &md, ms: &ms)
        try runNative(function, entry: entry, sp: sp, memoryBase: md, memorySize: ms)
    }

    #if Interpreter
        /// Runs the precompiled body of the function whose frame is `sp`.
        ///
        /// Reached through the `callNative` instruction, the whole body of such a function apart
        /// from the `_return` after it.
        mutating func callNative(sp: Sp, md: inout Md, ms: inout Ms) throws {
            let function = sp.currentFunction.unsafelyUnwrapped
            try runNative(function, entry: function.nativeEntry.unsafelyUnwrapped, sp: sp, memoryBase: md, memorySize: ms)
            // The native body, or anything it called, may have grown memory 0 or switched the
            // current memory for another instance.
            CurrentMemory.mayUpdateCurrentInstance(instance: function.instance, md: &md, ms: &ms)
        }
    #endif
}

extension Execution {
    /// The address below which native code of precompiled functions raises "call stack exhausted".
    ///
    /// Computed by the outermost `callNative` of an execution and inherited by nested ones.
    static func nativeStackLimit(budget: Int?) -> UInt {
        var probe: UInt8 = 0
        let here = withUnsafeMutablePointer(to: &probe) { UInt(bitPattern: $0) }
        // Room left below the limit for the runtime and for host functions called from there.
        let reserve: UInt = 64 * 1024
        let low = UInt(wasmkit_current_thread_stack_low())
        let limit: UInt
        if let budget {
            limit = here > UInt(budget) ? here - UInt(budget) : 0
        } else if low != 0, here > low + reserve {
            limit = low + reserve
        } else {
            let fallback: UInt = 256 * 1024
            limit = here > fallback ? here - fallback : 0
        }
        // Never 0, which means "not computed yet".
        return max(limit, low + reserve, 1)
    }
}

extension CodeBody {
    /// The first instruction of the compiled body, if there is one.
    var compiledBaseAddress: Pc? {
        switch self {
        case .compiled(let iseq), .debuggable(_, let iseq): return iseq.baseAddress
        case .uncompiled: return nil
        }
    }
}

#if !$Embedded

    /// The arguments of ``Execution/enterNativeRoot(_:sp:caller:)``, which reaches native code
    /// through a C function pointer and so cannot capture them.
    private struct NativeRootContext {
        let execution: UnsafeMutablePointer<Execution>
        let function: EntityHandle<WasmFunctionEntity>
        let sp: Sp
        let caller: Sp
        var error: Error?
    }

    private let wasmkitAOTNativeRootEntry: @convention(c) (UnsafeMutableRawPointer?) -> Void = { raw in
        guard let raw else { return }
        let context = raw.assumingMemoryBound(to: NativeRootContext.self)
        do {
            try context.pointee.execution.pointee.enterNative(
                context.pointee.function, sp: context.pointee.sp, caller: context.pointee.caller)
        } catch {
            context.pointee.error = error
        }
    }

#endif
