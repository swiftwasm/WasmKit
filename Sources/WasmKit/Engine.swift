import _CWasmKit.Platform

import struct WasmParser.WasmFeatureSet

/// A WebAssembly execution engine.
///
/// An engine is responsible storing the configuration for the execution of
/// WebAssembly code such as interpreting mode, enabled features, etc.
/// Typically, you will need a single engine instance per application.
public final class Engine {
    static let isAddressSanitizerEnabled = wasmkit_address_sanitizer_enabled() == 1

    /// The engine configuration.
    public let configuration: EngineConfiguration
    let interceptor: EngineInterceptor?
    let funcTypeInterner: Interner<FunctionType>

    /// Whether this engine has an interceptor which is unsafe to share with
    /// concurrently executing stores.
    package var hasInterceptor: Bool { interceptor != nil }

    /// Create a new execution engine.
    ///
    /// - Parameters:
    ///   - configuration: The engine configuration.
    ///   - interceptor: An optional runtime interceptor to intercept execution of instructions.
    public init(
        configuration: EngineConfiguration = EngineConfiguration(),
        interceptor: EngineInterceptor? = nil
    ) {
        var configuration = configuration

        // If mprotect-based memory bounds checking is unavailable on the current platform,
        // incompatible with AddressSanitizer, or explicitly requested with token threading,
        // fall back to software bounds checking.
        if WASMKIT_MPROTECT_BOUND_CHECKING == 0
            || Engine.isAddressSanitizerEnabled
            || (configuration.memoryBoundsChecking == .mprotect && configuration.threadingModel == .token)
        {
            configuration.memoryBoundsChecking = .software
        }

        self.configuration = configuration
        self.interceptor = interceptor
        self.funcTypeInterner = Interner()
    }

    /// Migration aid for the old ``Runtime/instantiate(module:)``
    @available(*, unavailable, message: "Use ``Module/instantiate(store:imports:)`` instead")
    public func instantiate(module: Module) -> Instance { fatalError() }
}

// `configuration` is immutable and `funcTypeInterner` synchronizes its mutable
// state. Concurrent clients must reject engines with interceptors, whose
// implementations are not currently Sendable.
extension Engine: @unchecked Sendable {}

/// The configuration for the WebAssembly execution engine.
public struct EngineConfiguration: Sendable {
    /// The threading model, which determines how to dispatch instruction
    /// execution, to use for the virtual machine interpreter.
    public enum ThreadingModel: Sendable {
        /// Direct threaded code
        /// - Note: This is the default model for platforms that support
        /// `musttail` calls.
        case direct
        /// Indirect threaded code
        /// - Note: This is a fallback model for platforms that do not support
        /// `musttail` calls.
        case token

        static var useDirectThreadedCode: Bool {
            return WASMKIT_USE_DIRECT_THREADED_CODE == 1
        }

        static var defaultForCurrentPlatform: ThreadingModel {
            #if os(WASI)
                return .token
            #else
                return useDirectThreadedCode ? .direct : .token
            #endif
        }
    }

    /// The threading model to use for the virtual machine interpreter.
    public var threadingModel: ThreadingModel

    /// The compilation mode of WebAssembly modules to the internal virtual
    /// machine instruction sequence.
    public enum CompilationMode: Sendable {
        /// Eager compilation, where the module is compiled to the internal
        /// instruction sequence immediately after instantiation.
        case eager

        /// Lazy compilation, where the module is compiled to the internal
        /// instruction sequence only when the first function is called.
        case lazy
    }

    /// The compilation mode to use for WebAssembly modules.
    public var compilationMode: CompilationMode

    /// The stack size in bytes for the virtual machine interpreter. (Default: 512KB)
    ///
    /// Note: Typically, there are three kinds of stacks in a WebAssembly execution:
    /// 1. The native stack, which is used for native function calls.
    /// 2. The interpreter stack, which is used for allocating "local"
    ///    variables in the WebAssembly function and call frames of the
    ///    WebAssembly-level function calls.
    /// 3. The shadow stack, which is used by WebAssembly programs compiled
    ///    by LLVM-based compilers to implement pointers to local variables.
    ///    This stack is allocated in the WebAssembly memory space by
    ///    wasm-ld, so the interpreter does not care about it.
    ///
    /// The stack size here refers to the second stack, the interpreter stack
    /// size, so you may need to increase this value if you see
    /// "call stack exhausted" ``Trap`` errors thrown by the interpreter.
    public var stackSize: Int

    /// The WebAssembly features that can be used by Wasm modules running on this engine.
    public var features: WasmFeatureSet

    /// Linear memory bounds checking strategy.
    public enum MemoryBoundsChecking: Sendable {
        /// Request `mprotect` + signal based traps, but fall back to software checks if unavailable.
        case mprotect
        /// Always use software bounds checks.
        case software

        static var canUseMprotectMemoryBoundsChecking: Bool {
            return WASMKIT_MPROTECT_BOUND_CHECKING == 1
        }

        static var defaultForCurrentPlatform: MemoryBoundsChecking {
            if canUseMprotectMemoryBoundsChecking {
                return .mprotect
            } else {
                return .software
            }
        }
    }

    /// Preferred linear memory bounds checking strategy.
    ///
    /// This value is advisory: the engine may use a different strategy when the
    /// requested one is unavailable, incompatible with other configuration (for
    /// example threading model), or otherwise not applicable.
    public var memoryBoundsChecking: MemoryBoundsChecking

    /// FIXME: Make it public once we add mprotect-based bounds checking with JIT.
    /// Extra reserved bytes after the 4 GiB wasm32 address space for future
    /// unchecked constant-offset accesses in JIT code.
    internal var memoryOffsetGuardSize: Int = 64 * 1024

    /// Overrides whether the translator folds an adjacent pair of integer
    /// operations into a two-operation superinstruction. `nil` (the default)
    /// leaves the decision to the threading model.
    ///
    /// The integer superinstructions are emitted under direct threading only:
    /// under token threading the extra arms of `doExecute`'s one big `switch`
    /// cost more dispatch than the fold saves (see
    /// `InstructionTranslator.foldsBinaryPairs(of:)`). The disassembler can only
    /// decode a *token*-threaded instruction sequence, though, so
    /// `wasmkit-cli explore` and the translator tests set this to `true` in
    /// order to see the code the default engine actually runs.
    @_spi(OnlyForCLI)
    public var foldsIntegerOperationPairs: Bool? = nil

    /// Overrides whether the translator hands an integer value from the
    /// instruction that produces it to the instruction that consumes it in the
    /// accumulator register `ireg`, instead of through a frame slot. `nil` (the
    /// default) leaves the decision to the threading model.
    ///
    /// Same trade-off, and same escape hatch, as
    /// ``foldsIntegerOperationPairs``: the accumulator forms are emitted under
    /// direct threading only, and the disassembler can only decode a
    /// *token*-threaded instruction sequence, so `wasmkit-cli explore` and the
    /// translator tests set this to `true` to see what the default engine
    /// compiles.
    @_spi(OnlyForCLI)
    public var usesAccumulator: Bool? = nil

    /// Overrides whether the translator emits the two-code-slot ("narrow")
    /// encoding of a load/store on a 32-bit memory. `nil` (the default) leaves
    /// the decision to the threading model.
    ///
    /// Same escape hatch as ``usesAccumulator``, and needed for the same
    /// reason: the narrow encoding is emitted under direct threading only (see
    /// `InstructionTranslator.emitsNarrowMemoryAccess`), the accumulator forms
    /// of the loads and stores exist *only* for that encoding, and the
    /// disassembler can only decode a token-threaded sequence -- so
    /// `wasmkit-cli explore` and the translator tests turn it on to see the
    /// code the default engine actually runs.
    @_spi(OnlyForCLI)
    public var emitsNarrowMemoryAccess: Bool? = nil

    /// Overrides whether the translator encodes a constant operand into the
    /// instruction (`i32AddImm`, `brIfI32NeImm`, ...) instead of reading it
    /// from the constant pool. `nil` (the default) leaves the decision to the
    /// threading model.
    ///
    /// Same trade-off, and same escape hatch, as
    /// ``foldsIntegerOperationPairs``: the immediate-operand forms are emitted
    /// under direct threading only, and the disassembler can only decode a
    /// *token*-threaded instruction sequence, so `wasmkit-cli explore` and the
    /// translator tests set this to `true` to see what the default engine
    /// compiles.
    @_spi(OnlyForCLI)
    public var emitsImmediateOperands: Bool? = nil

    /// Initializes a new instance of `EngineConfiguration`.
    ///
    /// - Parameter threadingModel: The threading model to use for the virtual
    /// machine interpreter. If `nil`, the default threading model for the
    /// current platform will be used.
    /// - Parameter compilationMode: The compilation mode to use for WebAssembly
    /// modules. If `nil`, the default compilation mode (lazy) will be used.
    /// - Parameter stackSize: The stack size in bytes for the virtual machine
    /// interpreter. If `nil`, the default stack size (512KB) will be used.
    /// - Parameter features: The WebAssembly features that can be used by Wasm
    /// modules running on this engine.
    public init(
        threadingModel: ThreadingModel? = nil,
        compilationMode: CompilationMode? = nil,
        stackSize: Int? = nil,
        features: WasmFeatureSet = .default,
        memoryBoundsChecking: MemoryBoundsChecking? = nil,
    ) {
        self.threadingModel = threadingModel ?? .defaultForCurrentPlatform
        self.compilationMode = compilationMode ?? .lazy
        self.stackSize = stackSize ?? (1 << 19)
        self.features = features
        self.memoryBoundsChecking = memoryBoundsChecking ?? .defaultForCurrentPlatform
    }
}

extension Engine {
    func resolveType(_ type: InternedFuncType) -> FunctionType {
        return funcTypeInterner.resolve(type)
    }
    func internType(_ type: FunctionType) -> InternedFuncType {
        return funcTypeInterner.intern(type)
    }
}
