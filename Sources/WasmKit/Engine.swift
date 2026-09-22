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

    /// The head slot of the `returnCrossInstance` handler under this engine's
    /// threading model.
    ///
    /// `_return` hands a cross-instance return off by re-dispatching to that
    /// handler. Looking the slot up from a handler would mean a call (the
    /// handler table is a lazily initialised global), and a call means a
    /// stack frame on the hottest return path, so it is computed once here
    /// and read through the execution state instead.
    let crossInstanceReturnSlot: CodeSlot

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
        #if Interpreter
            self.crossInstanceReturnSlot = Instruction.returnCrossInstance(.init()).headSlot(
                threadingModel: configuration.threadingModel
            )
        #else
            self.crossInstanceReturnSlot = 0
        #endif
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
            #if $Embedded
                // Direct threading is available on an embedded target but not
                // chosen for it: whether the convention it is built with really
                // tail calls is a property of the target, and a wrong guess
                // there exhausts the stack rather than running slowly. An
                // embedded host asks for `.direct` deliberately.
                return .token
            #elseif arch(i386) || arch(x86_64) || arch(arm) || arch(arm64) || arch(arm64_32)
                return useDirectThreadedCode ? .direct : .token
            #else
                return .token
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

    /// Whether the engine instruments translated code to consume fuel as it runs. (Default: `false`)
    ///
    /// When enabled, give a store a budget with ``Store/fuel``. Execution traps once the budget
    /// is exhausted, and the store stays usable: set a new budget and call again.
    ///
    /// This is a translation-time property. Code translated by an engine without fuel metering is
    /// never metered, which is why this lives on the engine rather than on the store.
    public var fuelMetering: Bool

    /// How much of the machine stack functions compiled ahead of time by `wasmkit aot` may use,
    /// in bytes, measured from where the first of them is entered. (Default: `nil`)
    ///
    /// Such functions call each other on the machine stack rather than on the interpreter stack
    /// (see ``stackSize``), so runaway recursion among them raises "call stack exhausted" once
    /// they have used this much. `nil` lets them use the running thread's stack except for the
    /// last 64 KiB, or 256 KiB where the thread's stack bounds cannot be found out.
    public var nativeStackBudget: Int? = nil

    /// FIXME: Make it public once we add mprotect-based bounds checking with JIT.
    /// Extra reserved bytes after the 4 GiB wasm32 address space for future
    /// unchecked constant-offset accesses in JIT code.
    internal var memoryOffsetGuardSize: Int = 64 * 1024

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
    /// - Parameter fuelMetering: Whether translated code consumes fuel as it
    /// runs, so that execution can be bounded with ``Store/fuel``.
    public init(
        threadingModel: ThreadingModel? = nil,
        compilationMode: CompilationMode? = nil,
        stackSize: Int? = nil,
        features: WasmFeatureSet = .default,
        memoryBoundsChecking: MemoryBoundsChecking? = nil,
        fuelMetering: Bool = false,
    ) {
        self.threadingModel = threadingModel ?? .defaultForCurrentPlatform
        self.compilationMode = compilationMode ?? .lazy
        self.stackSize = stackSize ?? (1 << 19)
        self.features = features
        self.memoryBoundsChecking = memoryBoundsChecking ?? .defaultForCurrentPlatform
        self.fuelMetering = fuelMetering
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
