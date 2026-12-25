import WasmParser

import struct WasmTypes.FunctionType

/// A WebAssembly guest function or host function.
///
/// > Note:
/// <https://webassembly.github.io/spec/core/exec/runtime.html#function-instances>
///
/// ## Examples
///
/// This example section shows how to interact with WebAssembly process with ``Function``.
///
/// ### Print Int32 given by WebAssembly process
///
/// ```swift
/// Function(store: store, parameters: [.i32]) { _, args in
///     print(args[0])
///     return []
/// }
/// ```
///
/// ### Print a UTF-8 string passed by a WebAssembly module instance
///
/// ```swift
/// Function(store: store, parameters: [.i32, .i32]) { caller, args in
///     let (stringPtr, stringLength) = (Int(args[0].i32), Int(args[1].i32))
///     guard let memory = caller.instance?.exports[memory: "memory"] else {
///         fatalError("Missing \"memory\" export")
///     }
///     let bytesRange = stringPtr..<(stringPtr + stringLength)
///     print(String(decoding: memory.data[bytesRange], as: UTF8.self))
///     return []
/// }
/// ```
public struct Function: Equatable {
    /// The type of a host function implementation closure.
    public typealias Implementation = (borrowing Caller, [Value]) throws -> [Value]

    /// A host function that reads its parameters from, and writes its results
    /// into, buffers the engine supplies.
    ///
    /// The array-based form has to allocate for every call, and on a small
    /// device an allocation costs far more than the work most host functions
    /// do. The buffers are valid only for the duration of the call.
    public typealias RawImplementation = (
        borrowing Caller, UnsafeBufferPointer<Value>, UnsafeMutableBufferPointer<Value>
    ) throws -> Void

    internal let handle: InternalFunction
    let store: Store

    internal init(handle: InternalFunction, store: Store) {
        self.handle = handle
        self.store = store
    }

    /// Creates a new function instance backed by a native host function.
    ///
    /// - Parameters:
    ///   - store: The store to allocate the function in.
    ///   - parameters: The types of the function parameters.
    ///   - results: The types of the function results.
    ///   - body: The implementation of the function.
    public init(
        store: Store,
        parameters: [ValueType], results: [ValueType] = [],
        body: @escaping Implementation
    ) {
        self.init(store: store, type: FunctionType(parameters: parameters, results: results), body: body)
    }

    /// Creates a new function instance backed by a native host function.
    ///
    /// - Parameters:
    ///   - store: The store to allocate the function in.
    ///   - type: The signature type of the function.
    ///   - body: The implementation of the function.
    public init(
        store: Store,
        type: FunctionType,
        body: @escaping Implementation
    ) {
        self.init(
            handle: store.allocator.allocate(
                type: type, implementation: Function.adapting(body, results: type.results),
                engine: store.engine),
            store: store)
    }

    /// Wraps an array-based host function in the buffer-based form the engine
    /// calls, materialising the arrays and checking the results it returns.
    static func adapting(
        _ body: @escaping Implementation, results: [ValueType]
    ) -> RawImplementation {
        { caller, parameters, out in
            let produced = try body(caller, Array(parameters))
            guard produced.count == results.count else {
                throw Trap(.resultTypesMismatch(expected: results, got: produced))
            }
            for index in 0..<produced.count {
                do {
                    try produced[index].checkType(results[index])
                } catch {
                    throw Trap(.resultTypesMismatch(expected: results, got: produced))
                }
                out[index] = produced[index]
            }
        }
    }

    /// Creates a function backed by a host implementation that does not
    /// allocate to receive its parameters.
    public init(
        store: Store,
        parameters: [ValueType], results: [ValueType] = [],
        raw body: @escaping RawImplementation
    ) {
        let type = FunctionType(parameters: parameters, results: results)
        self.init(
            handle: store.allocator.allocate(type: type, implementation: body, engine: store.engine),
            store: store)
    }

    package var wasmIndex: UInt32? {
        handle.isWasm ? handle.wasm.index : nil
    }

    /// The signature type of the function.
    public var type: FunctionType {
        store.allocator.funcTypeInterner.resolve(handle.type)
    }

    /// Invokes a function of the given address with the given parameters.
    ///
    /// - Parameters:
    ///   - arguments: The arguments to pass to the function.
    /// - Throws: A trap if the function invocation fails.
    /// - Returns: The results of the function invocation.
    @discardableResult
    public func invoke(_ arguments: [Value] = []) throws -> [Value] {
        var stack = ExecutionStack(engine: store.engine)
        return try handle.invoke(arguments, store: store, stack: &stack)
    }

    /// Invokes a function of the given address with the given parameters.
    ///
    /// - Parameter
    ///   - arguments: The arguments to pass to the function.
    /// - Throws: A trap if the function invocation fails.
    /// - Returns: The results of the function invocation.
    /// Invokes the function on a stack the caller owns.
    ///
    /// ``invoke(_:)`` allocates a stack for the call and frees it again, which
    /// is the right default but is worth avoiding when calling in repeatedly
    /// and allocation is expensive. The stack is taken `inout` so that a host
    /// function called from here cannot run a second guest on the same one.
    @discardableResult
    public func invoke(
        _ arguments: [Value] = [], on stack: inout ExecutionStack
    ) throws -> [Value] {
        return try handle.invoke(arguments, store: store, stack: &stack)
    }

    @discardableResult
    public func callAsFunction(_ arguments: [Value] = []) throws -> [Value] {
        return try invoke(arguments)
    }

    /// Invokes a function of the given address with the given parameters.
    ///
    /// - Parameters:
    ///   - arguments: The arguments to pass to the function.
    ///   - runtime: The runtime to use for the function invocation.
    /// - Throws: A trap if the function invocation fails.
    /// - Returns: The results of the function invocation.
    @available(*, deprecated, renamed: "invoke(_:)")
    @discardableResult
    public func invoke(_ arguments: [Value] = [], runtime: Runtime) throws -> [Value] {
        return try invoke(arguments)
    }
}

@available(*, deprecated, renamed: "Function", message: "Use Function instead")
public typealias FunctionInstance = Function

struct InternalFunction: Equatable, Hashable {
    private let _storage: Int

    var bitPattern: Int { _storage }

    init(bitPattern: Int) {
        _storage = bitPattern
    }

    /// Returns `true` if the function is defined as a Wasm function in its original module.
    /// Returns `false` if the function is implemented by the host.
    var isWasm: Bool {
        _storage & 0b1 == 0
    }

    var type: InternedFuncType {
        if isWasm {
            return wasm.type
        } else {
            return host.type
        }
    }

    static func wasm(_ handle: EntityHandle<WasmFunctionEntity>) -> InternalFunction {
        assert(MemoryLayout<WasmFunctionEntity>.alignment >= 2)
        return InternalFunction(bitPattern: handle.bitPattern | 0b0)
    }

    static func host(_ handle: EntityHandle<HostFunctionEntity>) -> InternalFunction {
        assert(MemoryLayout<HostFunctionEntity>.alignment >= 2)
        return InternalFunction(bitPattern: handle.bitPattern | 0b1)
    }

    // A function reference is never null, so these do not check.
    var wasm: EntityHandle<WasmFunctionEntity> {
        EntityHandle(unsafe: UnsafeMutablePointer(bitPattern: bitPattern & ~0b0).unsafelyUnwrapped)
    }
    var host: EntityHandle<HostFunctionEntity> {
        EntityHandle(unsafe: UnsafeMutablePointer(bitPattern: bitPattern & ~0b1).unsafelyUnwrapped)
    }
}

extension InternalFunction: ValidatableEntity {
    static func createOutOfBoundsError(index: Int, count: Int) -> WasmKitError {
        WasmKitError(message: .indexOutOfBounds("function", index, max: count))
    }
}

extension InternalFunction {
    func invoke(
        _ arguments: [Value], store: Store, stack: inout ExecutionStack
    ) throws -> [Value] {
        if isWasm {
            let entity = wasm
            let resolvedType = store.engine.resolveType(entity.type)
            try check(functionType: resolvedType, parameters: arguments)
            return try executeWasm(
                store: store,
                function: self,
                type: resolvedType,
                arguments: arguments,
                stack: &stack
            )
        } else {
            // A host function does not run on the guest stack at all.
            return try invokeHost(arguments, store: store)
        }
    }

    func invokeHost(_ arguments: [Value], store: Store) throws -> [Value] {
        let entity = host
        let resolvedType = store.engine.resolveType(entity.type)
        try check(functionType: resolvedType, parameters: arguments)
        let caller = Caller(instanceHandle: nil, store: store)
        var results = [Value](repeating: .i32(0), count: resolvedType.results.count)
        let implementation = entity.implementation
        try arguments.withUnsafeBufferPointer { parameters in
            try results.withUnsafeMutableBufferPointer { out in
                try implementation(caller, parameters, out)
            }
        }
        try check(functionType: resolvedType, results: results)
        return results
    }

    private func check(expectedTypes: [ValueType], values: [Value]) -> Bool {
        guard expectedTypes.count == values.count else { return false }
        return zip(values, expectedTypes).allSatisfy { $0.matches($1) }
    }

    private func check(functionType: FunctionType, parameters: [Value]) throws {
        guard check(expectedTypes: functionType.parameters, values: parameters) else {
            throw Trap(.parameterTypesMismatch(expected: functionType.parameters, got: parameters))
        }
    }

    private func check(functionType: FunctionType, results: [Value]) throws {
        guard check(expectedTypes: functionType.results, values: results) else {
            throw Trap(.resultTypesMismatch(expected: functionType.results, got: results))
        }
    }

    /// The compiled instruction sequence, or `nil` when there is none to point
    /// at: a host function, or a wasm function that has not been compiled yet.
    ///
    /// `InternalFunction` is a tagged pointer, so reading `wasm` for a host
    /// function reinterprets a `HostFunctionEntity` allocation as a
    /// `WasmFunctionEntity`. Callers that cannot guarantee a compiled wasm
    /// callee must use this instead of ``assumeCompiled()``.
    func compiledIseq() -> InstructionSequence? {
        guard isWasm else { return nil }
        return self.wasm.withValue { $0.instructionSequence }
    }

    /// - Precondition: the callee is a wasm function and is already compiled.
    ///   Only the engine's `internalCall` path guarantees this, because
    ///   `compilingCall` rewrites itself to `internalCall` after compiling.
    @inline(__always)
    func assumeCompiled() -> (
        InstructionSequence,
        function: EntityHandle<WasmFunctionEntity>
    ) {
        let entity = self.wasm
        // Unchecked: this runs on every internal call.
        return (entity.withValue { $0.compiledSequence }, entity)
    }

    /// The address a `directCall` to this function holds, or nil when it has
    /// to be called through the entity: its code has no ``CallHeader``, its
    /// frame image is too large for the fixed-size copies, or it can be stopped
    /// in by a debugger, which follows calls through the instructions it knows.
    ///
    /// - Precondition: the function is a compiled wasm function with the code `iseq`.
    func directCallEntry(iseq: InstructionSequence) -> Pc? {
        let entity = self.wasm
        let savedSlotsOffset = -StackLayout.numberOfSavingSlots * MemoryLayout<UntypedValue>.stride
        guard iseq.hasCallHeader, iseq.frameInitOffset >= savedSlotsOffset - CallHeader.maxFrameInitByteCount,
            !entity.instance.isDebuggable
        else { return nil }
        CallHeader(entry: iseq.baseAddress).rawFunction = UInt64(UInt(bitPattern: entity.bitPattern))
        entity.withValue { $0.directEntry = iseq.baseAddress }
        return iseq.baseAddress
    }
}

/// A function defined by a module.
///
/// Instantiating a module makes one of these for each of its functions, tens
/// of thousands for a large module, of which few are ever called. The entity
/// is therefore kept to 40 bytes, and what only a compiled function has is in
/// a ``CompiledCode`` record of its own.
struct WasmFunctionEntity: ~Copyable {
    /// What a compiled function has beyond its entity.
    struct CompiledCode {
        var sequence: InstructionSequence
        let source: InternalUncompiledCode
    }

    // The fields an indirect call reads come first, next to each other.
    let instance: InternalInstance
    let type: InternedFuncType
    let index: FunctionIndex
    /// The address of the function's code if a call can enter it knowing no
    /// more than that, as a `directCall` does, or zero. See
    /// ``InternalFunction/directCallEntry(iseq:)``.
    private var directEntryBits: UInt = 0
    /// The address of the function's `Code` while it is not compiled, and of
    /// its ``CompiledCode`` once it is, tagged in the low bits with one of the
    /// constants below.
    private var codeWord: UInt
    private static var tagMask: UInt { 0b11 }
    private static var compiledTag: UInt { 0b01 }
    private static var debuggableTag: UInt { 0b10 }
    private let localSlotCount: UInt32
    private let expressionSize: UInt32

    /// See ``directEntryBits``. Setting ``code`` clears it.
    var directEntry: Pc? {
        @inline(__always) get { Pc(bitPattern: directEntryBits) }
        set { directEntryBits = UInt(bitPattern: newValue) }
    }

    /// The number of slots the function's locals take, without its parameters.
    var numberOfNonParameterLocalSlots: Int { Int(localSlotCount) }
    /// The size of the function body in bytes, which sizes its constant pool.
    var codeSize: Int { Int(expressionSize) }

    private var compiledCode: UnsafeMutablePointer<CompiledCode>? {
        @inline(__always) get {
            guard codeWord & Self.tagMask != 0 else { return nil }
            return UnsafeMutablePointer(bitPattern: codeWord & ~Self.tagMask)
        }
    }

    /// The compiled code, or nil for a function that has not been compiled.
    var instructionSequence: InstructionSequence? {
        @inline(__always) get { compiledCode?.pointee.sequence }
    }

    /// The compiled code.
    ///
    /// - Precondition: the function is compiled. Not checked: calls read this.
    var compiledSequence: InstructionSequence {
        @inline(__always) get {
            UnsafeMutablePointer<CompiledCode>(bitPattern: codeWord & ~Self.tagMask).unsafelyUnwrapped.pointee.sequence
        }
    }

    var code: CodeBody {
        get {
            guard let compiled = compiledCode else {
                return .uncompiled(InternalUncompiledCode(unsafe: UnsafeMutablePointer(bitPattern: codeWord).unsafelyUnwrapped))
            }
            if codeWord & Self.tagMask == Self.debuggableTag {
                return .debuggable(compiled.pointee.sequence, compiled.pointee.source)
            }
            return .compiled(compiled.pointee.sequence)
        }
        set {
            directEntryBits = 0
            let sequence: InstructionSequence
            let tag: UInt
            switch newValue {
            case .uncompiled(let source):
                if let compiled = compiledCode {
                    Self.retire(compiled.pointee.sequence, replacement: nil)
                    compiled.deallocate()
                }
                codeWord = UInt(bitPattern: source.bitPattern)
                return
            case .compiled(let iseq): (sequence, tag) = (iseq, Self.compiledTag)
            case .debuggable(let iseq, _): (sequence, tag) = (iseq, Self.debuggableTag)
            }
            if let compiled = compiledCode {
                Self.retire(compiled.pointee.sequence, replacement: sequence)
                compiled.pointee.sequence = sequence
                codeWord = UInt(bitPattern: compiled) | tag
            } else {
                let compiled = UnsafeMutablePointer<CompiledCode>.allocate(capacity: 1)
                compiled.initialize(
                    to: CompiledCode(
                        sequence: sequence,
                        source: InternalUncompiledCode(unsafe: UnsafeMutablePointer(bitPattern: codeWord).unsafelyUnwrapped)))
                codeWord = UInt(bitPattern: compiled) | tag
            }
        }
    }

    /// A `directCall` linked to the old code holds its address and does not
    /// look at the entity again. Frames that are running it go on doing so.
    private static func retire(_ old: InstructionSequence, replacement: InstructionSequence?) {
        if old.hasCallHeader, old.baseAddress != replacement?.baseAddress {
            CallHeader(entry: old.baseAddress).retire()
        }
    }

    init(index: FunctionIndex, type: InternedFuncType, code: InternalUncompiledCode, instance: InternalInstance) {
        assert(MemoryLayout<Code>.alignment > Int(Self.tagMask) && MemoryLayout<CompiledCode>.alignment > Int(Self.tagMask))
        self.type = type
        self.instance = instance
        self.codeWord = UInt(bitPattern: code.bitPattern)
        // Read off the declarations of the locals, which are not expanded for a
        // function that is never translated. A `v128` local takes two slots.
        // The parser keeps both counts and the size of the body within 32 bits.
        (self.localSlotCount, self.expressionSize) = code.withValue {
            (UInt32(clamping: $0.localCount + $0.vectorLocalCount), UInt32($0.expressionSize))
        }
        self.index = index
    }

    deinit {
        compiledCode?.deallocate()
    }

    mutating func ensureCompiled(store: StoreRef) throws -> InstructionSequence {
        switch code {
        case .uncompiled(let code):
            return try compile(store: store, code: code)
        case .compiled(let iseq), .debuggable(let iseq, _):
            return iseq
        }
    }

    @inline(never)
    mutating func compile(store: StoreRef, code: InternalUncompiledCode) throws -> InstructionSequence {
        let store = store.value
        let engine = store.engine
        let type = self.type
        // A function's own type is the root frame's block type, and it does not
        // go through `resolveBlockType`. The translator is noncopyable, so this
        // cannot be a throw inside its `init`.
        try engine.resolveType(type).checkFitsInterpreter()
        let iseq = try code.withValue { code in
            try InstructionTranslator(
                allocator: store.allocator.iseqAllocator,
                engineConfiguration: engine.configuration,
                funcTypeInterner: engine.funcTypeInterner,
                module: instance,
                type: engine.resolveType(type),
                locals: code.locals,
                functionIndex: index,
                codeSize: code.expressionSize,
                isIntercepting: engine.interceptor != nil
            ).translate(code: code)
        }
        self.code = .compiled(iseq)
        return iseq
    }
}

extension EntityHandle<WasmFunctionEntity> {
    @inline(never)
    @discardableResult
    func ensureCompiled(store: StoreRef) throws -> InstructionSequence {
        switch self.code {
        case .uncompiled(let code):
            let iseq = try compileOrInstall(store: store, code: code)
            // Lets the calls that find the function at run time enter it as a
            // direct call does.
            _ = InternalFunction.wasm(self).directCallEntry(iseq: iseq)
            return iseq
        case .compiled(let iseq), .debuggable(let iseq, _):
            return iseq
        }
    }

    private func compileOrInstall(store: StoreRef, code: InternalUncompiledCode) throws -> InstructionSequence {
        #if os(Linux) && (arch(x86_64) || arch(arm64)) && !hasFeature(Embedded)
            if !store.value.acceleratorActivations.isEmpty,
                let iseq = store.value.acceleratorActivations[instance]?.install(function: self)
            {
                return iseq
            }
        #endif
        let original = try self.withValue {
            let iseq = try $0.compile(store: store, code: code)
            if $0.instance.isDebuggable {
                $0.code = .debuggable(iseq, code)
            } else {
                $0.code = .compiled(iseq)
            }
            return iseq
        }
        #if os(Linux) && arch(x86_64) && !hasFeature(Embedded)
            let value = store.value
            if !value.catalogActivations.isEmpty, let activation = value.catalogActivations[instance] {
                return activation.install(function: self, original: original, store: value)
            }
        #endif
        return original
    }
}

typealias InternalUncompiledCode = EntityHandle<Code>

/// A compiled instruction sequence.
struct InstructionSequence {
    let instructions: UnsafeMutableBufferPointer<CodeSlot>
    /// The maximum height of the value stack, which starts at `sp`.
    let maxStackHeight: Int

    /// The image the constants and the locals of a new frame start out as: the
    /// constants that were given a slot, then the default value of each
    /// non-parameter local slot. It ends right below the saved slots.
    ///
    /// The image is kept in one buffer so entering a function is a single
    /// contiguous copy. It is addressed the way the frame is: it occupies the
    /// bytes `frameInitOffset ..< -24` from ``frameInitAnchor``, just as it
    /// does from the new frame's `sp`, so a call copies it with the same
    /// offsets from both and computes no address.
    let frameInitAnchor: UnsafeRawPointer
    /// The byte offset of the start of the image from ``frameInitAnchor``, and
    /// from `sp`. Never above the saved slots, `-24`.
    let frameInitOffset: Int

    /// The largest frame-initialization image, in bytes, that a call copies
    /// with fixed-size moves instead of `memcpy`.
    static let smallFrameInitByteCount = 128

    /// Whether the frame-initialization image is at most
    /// ``smallFrameInitByteCount`` bytes, so `internalCall` can enter the
    /// function without the throwing `internalCallSlow` path.
    var hasSmallFrameInit: Bool {
        let savedSlotsOffset = -StackLayout.numberOfSavingSlots * MemoryLayout<UntypedValue>.stride
        return frameInitOffset >= savedSlotsOffset - Self.smallFrameInitByteCount
    }

    /// The frame-initialization image as a buffer.
    var frameInit: UnsafeBufferPointer<UntypedValue> {
        let savedSlotsOffset = -StackLayout.numberOfSavingSlots * MemoryLayout<UntypedValue>.stride
        return UnsafeBufferPointer(
            start: (frameInitAnchor + frameInitOffset).assumingMemoryBound(to: UntypedValue.self),
            count: (savedSlotsOffset - frameInitOffset) / MemoryLayout<UntypedValue>.stride
        )
    }

    /// The number of slots from the start of the parameter area to `sp`. See
    /// ``StackLayout/entryOffset``.
    let entryOffset: Int

    /// The number of slots the parameters take.
    let parameterSlotCount: Int

    /// Whether a ``CallHeader`` precedes the code, with the frame image right
    /// below it. The translator lays its code out that way; sequences made
    /// elsewhere have no header.
    let hasCallHeader: Bool

    init(
        instructions: UnsafeMutableBufferPointer<CodeSlot>,
        maxStackHeight: Int,
        frameInit: (anchor: UnsafeRawPointer, offset: Int),
        entryOffset: Int,
        parameterSlotCount: Int,
        hasCallHeader: Bool = false
    ) {
        assert(!hasCallHeader || frameInit.anchor == UnsafeRawPointer(instructions.baseAddress))
        self.hasCallHeader = hasCallHeader
        self.instructions = instructions
        self.maxStackHeight = maxStackHeight
        self.frameInitAnchor = frameInit.anchor
        self.frameInitOffset = frameInit.offset
        self.entryOffset = entryOffset
        self.parameterSlotCount = parameterSlotCount
    }

    var baseAddress: UnsafeMutablePointer<CodeSlot> {
        self.instructions.baseAddress!
    }

}

/// What a call needs to enter a function, in the three slots before the
/// function's code.
///
/// A call that reaches its callee through the function entity reads two cache
/// lines of the entity before it gets to the code, and they are seldom in the
/// cache for a callee that was not called just now. A `directCall` holds the
/// address of the code instead and finds the rest here, on the line it is
/// about to execute, with the frame image right below.
struct CallHeader {
    static let slotCount = 3

    /// The largest frame-initialization image, in bytes, that a `directCall`
    /// copies. A function with a larger one is called through its entity.
    static let maxFrameInitByteCount = 512

    /// The stack height of code that was replaced: no frame has room for it,
    /// so a `directCall` that still holds the address takes its slow path,
    /// which goes through the function entity. Far below what would wrap around.
    static let retiredStackHeight = Int(UInt32.max)

    let entry: Pc

    @inline(__always)
    init(entry: Pc) {
        self.entry = entry
    }

    /// The function, as a frame holds it. Zero until a call is linked to the code.
    var rawFunction: UInt64 {
        @inline(__always) get { entry[-3] }
        nonmutating set { entry[-3] = newValue }
    }

    /// The maximum height of the value stack, in slots from `sp`. It shares its
    /// slot with ``entryOffset``, each in 32 bits.
    var maxStackHeight: Int {
        @inline(__always) get { Int(UInt32(truncatingIfNeeded: entry[-2])) }
        nonmutating set { entry[-2] = (entry[-2] & ~0xffff_ffff) | UInt64(UInt32(clamping: newValue)) }
    }

    /// The number of slots from the start of the parameter area to `sp`, which
    /// a call that does not know its callee until it runs places `sp` with.
    var entryOffset: Int {
        @inline(__always) get { Int(UInt32(truncatingIfNeeded: entry[-2] >> 32)) }
    }

    /// The byte offset of the start of the frame image from the code, and from
    /// the new frame's `sp`.
    var frameInitOffset: Int {
        @inline(__always) get { Int(truncatingIfNeeded: entry[-1]) }
        nonmutating set { entry[-1] = UInt64(truncatingIfNeeded: newValue) }
    }

    func initialize(maxStackHeight: Int, frameInitOffset: Int, entryOffset: Int) {
        self.rawFunction = 0
        // An offset that does not fit is stored as a height no frame has room for.
        let offset = UInt32(exactly: entryOffset)
        entry[-2] = UInt64(offset ?? 0) << 32 | UInt64(offset == nil ? UInt32.max : UInt32(clamping: maxStackHeight))
        self.frameInitOffset = frameInitOffset
    }

    /// Sends the calls that hold the address of this code to their slow path.
    func retire() {
        maxStackHeight = Self.retiredStackHeight
    }
}

enum CodeBody {
    case uncompiled(InternalUncompiledCode)
    case compiled(InstructionSequence)
    /// The sequence comes first, as in `compiled`, so that reading it does not
    /// depend on which of the two cases this is.
    case debuggable(InstructionSequence, InternalUncompiledCode)

    var instructionSequence: InstructionSequence? {
        switch self {
        case .compiled(let iseq), .debuggable(let iseq, _): return iseq
        case .uncompiled: return nil
        }
    }
}

extension Reference {
    static func function(from value: InternalFunction) -> Reference {
        // TODO: Consider having internal reference representation instead
        //       of public one in WasmTypes
        return .function(value.bitPattern)
    }
}

extension EntityHandle<WasmFunctionEntity> {
    var type: InternedFuncType { withValue { $0.type } }
    var instance: InternalInstance { withValue { $0.instance } }
    var index: FunctionIndex { withValue { $0.index } }
    var numberOfNonParameterLocalSlots: Int { withValue { $0.numberOfNonParameterLocalSlots } }
    var codeSize: Int { withValue { $0.codeSize } }
    var code: CodeBody { withValue { $0.code } }
    var instructionSequence: InstructionSequence? {
        @inline(__always) get { withValue { $0.instructionSequence } }
    }
    var directEntry: Pc? {
        @inline(__always) get { withValue { $0.directEntry } }
    }
}
