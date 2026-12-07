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
/// try Function(store: store, parameters: [.i32]) { _, args in
///     print(args[0])
///     return []
/// }
/// ```
///
/// ### Print a UTF-8 string passed by a WebAssembly module instance
///
/// ```swift
/// try Function(store: store, parameters: [.i32, .i32]) { caller, args in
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
    /// - Throws: `WasmKitError` if a parameter or result type refers to a type
    ///   the store's engine has not registered, or if the signature is new and
    ///   the engine already holds `EngineConfiguration.maxTypeCount` types.
    public init(
        store: Store,
        parameters: [ValueType], results: [ValueType] = [],
        body: @escaping Implementation
    ) throws(WasmKitError) {
        try self.init(store: store, type: FunctionType(parameters: parameters, results: results), body: body)
    }

    /// Creates a new function instance backed by a native host function.
    ///
    /// - Parameters:
    ///   - store: The store to allocate the function in.
    ///   - type: The signature type of the function.
    ///   - body: The implementation of the function.
    /// - Throws: `WasmKitError` if a parameter or result type refers to a type
    ///   the store's engine has not registered, or if the signature is new and
    ///   the engine already holds `EngineConfiguration.maxTypeCount` types.
    public init(
        store: Store,
        type: FunctionType,
        body: @escaping Implementation
    ) throws(WasmKitError) {
        self.init(
            handle: try store.allocator.allocate(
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
                    try produced[index].checkType(results[index], in: caller.store.allocator.typeRegistry)
                } catch {
                    throw Trap(.resultTypesMismatch(expected: results, got: produced))
                }
                out[index] = produced[index]
            }
        }
    }

    /// Creates a function backed by a host implementation that does not
    /// allocate to receive its parameters.
    ///
    /// - Throws: `WasmKitError` if a parameter or result type refers to a type
    ///   the store's engine has not registered, or if the signature is new and
    ///   the engine already holds `EngineConfiguration.maxTypeCount` types.
    public init(
        store: Store,
        parameters: [ValueType], results: [ValueType] = [],
        raw body: @escaping RawImplementation
    ) throws(WasmKitError) {
        let type = FunctionType(parameters: parameters, results: results)
        self.init(
            handle: try store.allocator.allocate(type: type, implementation: body, engine: store.engine),
            store: store)
    }

    /// The signature type of the function.
    public var type: FunctionType {
        store.allocator.typeRegistry.resolve(handle.type)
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
            try check(functionType: resolvedType, parameters: arguments, in: store.allocator.typeRegistry)

            #if JavaScriptCoreBackend && canImport(JavaScriptCore)
                if store.engine.configuration.executionBackend == .javaScriptCore {
                    let results = try entity.invokeThroughJavaScriptCore(funcType: resolvedType, arguments: arguments)
                    try check(functionType: resolvedType, results: results, in: store.allocator.typeRegistry)
                    return results
                }
            #endif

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
        try check(functionType: resolvedType, parameters: arguments, in: store.allocator.typeRegistry)
        let caller = Caller(instanceHandle: nil, store: store)
        var results = [Value](repeating: .i32(0), count: resolvedType.results.count)
        let implementation = entity.implementation
        try arguments.withUnsafeBufferPointer { parameters in
            try results.withUnsafeMutableBufferPointer { out in
                try implementation(caller, parameters, out)
            }
        }
        try check(functionType: resolvedType, results: results, in: store.allocator.typeRegistry)
        return results
    }

    private func check(expectedTypes: [ValueType], values: [Value], in registry: TypeRegistry) -> Bool {
        guard expectedTypes.count == values.count else { return false }
        return zip(values, expectedTypes).allSatisfy { $0.matches($1, in: registry) }
    }

    private func check(functionType: FunctionType, parameters: [Value], in registry: TypeRegistry) throws {
        guard check(expectedTypes: functionType.parameters, values: parameters, in: registry) else {
            throw Trap(.parameterTypesMismatch(expected: functionType.parameters, got: parameters))
        }
    }

    private func check(functionType: FunctionType, results: [Value], in registry: TypeRegistry) throws {
        guard check(expectedTypes: functionType.results, values: results, in: registry) else {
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
        return self.wasm.code.instructionSequence
    }

    /// - Precondition: the callee is a wasm function and is already compiled.
    ///   Only the engine's `internalCall` path guarantees this, because
    ///   `compilingCall` rewrites itself to `internalCall` after compiling.
    func assumeCompiled() -> (
        InstructionSequence,
        function: EntityHandle<WasmFunctionEntity>
    ) {
        let entity = self.wasm
        // Unchecked: this runs on every internal call. Both compiled cases
        // keep the sequence first in their payload, so this is a single load.
        return (entity.code.instructionSequence.unsafelyUnwrapped, entity)
    }
}

struct WasmFunctionEntity {
    let type: InternedFuncType
    let instance: InternalInstance
    let index: FunctionIndex
    let numberOfNonParameterLocalSlots: Int
    /// The size of the function body in bytes, which sizes its constant pool.
    let codeSize: Int
    var code: CodeBody

    init(index: FunctionIndex, type: InternedFuncType, code: InternalUncompiledCode, instance: InternalInstance) {
        self.type = type
        self.instance = instance
        self.code = .uncompiled(code)
        self.numberOfNonParameterLocalSlots = code.locals.reduce(into: 0) { $0 += $1.stackSlotCount }
        self.codeSize = code.expression.count
        self.index = index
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
                typeRegistry: engine.typeRegistry,
                module: instance,
                type: engine.resolveType(type),
                locals: code.locals,
                functionIndex: index,
                codeSize: code.expression.count,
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
            return try self.withValue {
                let iseq = try $0.compile(store: store, code: code)
                if $0.instance.isDebuggable {
                    $0.code = .debuggable(iseq, code)
                } else {
                    $0.code = .compiled(iseq)
                }
                return iseq
            }
        case .compiled(let iseq), .debuggable(let iseq, _):
            return iseq
        }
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

    init(
        instructions: UnsafeMutableBufferPointer<CodeSlot>,
        maxStackHeight: Int,
        frameInit: (anchor: UnsafeRawPointer, offset: Int),
        entryOffset: Int,
        parameterSlotCount: Int
    ) {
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
}
