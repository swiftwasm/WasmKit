@preconcurrency import _CWasmKit

/// An explicit, process-wide installation of WasmKit's `SIGSEGV` and `SIGBUS` handlers.
///
/// Create one with ``install()``, use it from engines configured with
/// ``EngineConfiguration/MemoryBoundsChecking/SignalHandling/useRegistration(_:)``, and remove the
/// handlers with ``uninstall()`` once those engines are gone. See <doc:GuardPagesAndSignalHandling>.
public final class ProcessSignalRegistration: @unchecked Sendable, Equatable {
    /// An error installing, using or uninstalling a registration.
    public enum RegistrationError: Swift.Error, Equatable {
        /// Guard pages are unavailable: the platform lacks them, this is an AddressSanitizer
        /// build, or the engine uses the `token` threading model.
        case unsupportedPlatform
        /// WasmKit's handlers are already installed, by another registration or by an engine
        /// with ``EngineConfiguration/MemoryBoundsChecking/SignalHandling/automatic`` signal handling.
        case alreadyInstalled
        /// An engine still uses the registration.
        case inUse
        /// The registration has been uninstalled, or its uninstallation did not finish.
        case inactive
        /// Another component has installed its own handler for `signal` over WasmKit's.
        /// Nothing was restored.
        case handlerReplaced(signal: Int32)
        /// `sigaction` failed for `signal` with `errno`.
        case systemCallFailed(signal: Int32, errno: Int32)
    }

    private enum Phase {
        case installed
        case uninstalling
        case uninstalled
    }

    private struct State {
        var engineCount = 0
        var phase = Phase.installed
    }

    nonisolated(unsafe) private var state = PlatformMutex(State())

    private init() {}

    public static func == (lhs: ProcessSignalRegistration, rhs: ProcessSignalRegistration) -> Bool {
        lhs === rhs
    }

    /// Installs the process handlers for SIGSEGV and SIGBUS. Coordinate this
    /// operation with other libraries that register handlers for those signals.
    /// Engines with `.automatic` signal handling install the same handlers for
    /// the life of the process; after that, this throws `alreadyInstalled`.
    /// While this registration is installed, `.automatic` engines use software
    /// bounds checks. Keep this handle to uninstall later. Dropping it leaves
    /// the handlers installed.
    public static func install() throws(RegistrationError) -> ProcessSignalRegistration {
        guard EngineConfiguration.MemoryBoundsChecking.canUseMprotectMemoryBoundsChecking,
            !Engine.isAddressSanitizerEnabled
        else {
            throw RegistrationError.unsupportedPlatform
        }
        var signal: CInt = 0
        let error = wasmkit_install_trap_handlers(false, &signal)
        guard error == 0 else {
            if signal == 0 { throw RegistrationError.alreadyInstalled }
            throw RegistrationError.systemCallFailed(signal: signal, errno: error)
        }
        return ProcessSignalRegistration()
    }

    /// Restores the previous handlers after all engines using this registration are gone.
    ///
    /// The host must serialize this operation with other libraries' changes to
    /// SIGSEGV and SIGBUS. It must also ensure no thread is still executing or
    /// forwarding to the installed handler before unloading WasmKit's code or
    /// installing another registration.
    public func uninstall() throws(RegistrationError) {
        try state.withLock { state throws(RegistrationError) in
            if state.phase == .uninstalled { return }
            guard state.engineCount == 0 else { throw RegistrationError.inUse }
            // Keep teardown retryable while preventing use after lost ownership
            // or a system call failure that only restored one signal.
            state.phase = .uninstalling
            var signal: CInt = 0
            var replaced = false
            let error = wasmkit_uninstall_trap_handlers(&signal, &replaced)
            if replaced { throw RegistrationError.handlerReplaced(signal: signal) }
            guard error == 0 else {
                throw RegistrationError.systemCallFailed(signal: signal, errno: error)
            }
            state.phase = .uninstalled
        }
    }

    func acquire() throws(RegistrationError) {
        try state.withLock { state throws(RegistrationError) in
            guard state.phase == .installed else { throw RegistrationError.inactive }
            state.engineCount += 1
        }
    }

    func release() {
        state.withLock { $0.engineCount -= 1 }
    }

    /// Installs the handlers for `.automatic` engines, once per process.
    /// Returns false when they cannot be installed, for example because an
    /// explicit registration holds the signals or `sigaction` failed.
    static func installAutomatically() -> Bool {
        var signal: CInt = 0
        return wasmkit_install_trap_handlers(true, &signal) == 0
    }
}

/// Runs a callback with any enclosing guest guard parked on its own stack.
@inline(__always)
func withSuspendedTrapGuard<Result, Failure: Swift.Error>(
    _ body: () throws(Failure) -> Result
) throws(Failure) -> Result {
    let guardToResume = wasmkit_trap_guard_suspend()
    defer { wasmkit_trap_guard_resume(guardToResume) }
    return try body()
}

extension Engine {
    /// Tries to handle a fault from an active Wasm invocation. Pass the arguments
    /// received by the host's POSIX SA_SIGINFO signal handler. Return normally
    /// from that handler on true so the OS resumes the redirected context.
    /// On false, continue the host's signal handling.
    @inline(__always)
    public static func tryHandleWasmMemoryFault(
        signal: CInt, info: UnsafeRawPointer?, context: UnsafeMutableRawPointer?
    ) -> Bool {
        wasmkit_try_handle_memory_fault(signal, info, context)
    }
}
