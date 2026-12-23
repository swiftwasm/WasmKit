# Guard Pages and Fault Handling

Choose how out-of-bounds memory accesses reach WasmKit when linear memory is protected by guard pages.

## Overview

On 64-bit macOS, iOS, Linux and Android, WasmKit can back each 32-bit linear memory with a 4 GiB
virtual address reservation. The bytes past the memory's current size are inaccessible guard pages.
A guest access that lands there makes the CPU raise `SIGSEGV` or `SIGBUS`, and WasmKit turns that
signal into a WebAssembly trap. Shared memories require this, because another thread can grow them
at any time.

Signal handlers belong to the whole process, and other components may want them too: crash
reporters, language runtimes, or your own fault handling. ``EngineConfiguration/MemoryBoundsChecking/FaultHandling``
says how WasmKit fits in with them:

| Policy | Who installs the handler | When to use it |
| --- | --- | --- |
| `.automatic` | WasmKit, when the first engine is created | Most applications |
| `.useRegistration(_:)` | You, by calling ``ProcessSignalRegistration/install()`` | You need to control when the handler is installed and removed, and in which order relative to other handlers |
| `.useHostSignalHandler` | You, as your own handler function | You already own `SIGSEGV`/`SIGBUS` and want to decide what happens to every signal |

To turn guard pages off, use ``EngineConfiguration/MemoryBoundsChecking/software``. Every access is
then checked in software and no signal handlers are involved.

## Use the automatic policy

The default configuration uses guard pages with automatic fault handling, so most code needs
nothing:

```swift
let engine = try Engine()
```

which is the same as:

```swift
let configuration = EngineConfiguration(
    memoryBoundsChecking: .guardPages(
        faultHandling: .automatic
    )
)
let engine = try Engine(configuration: configuration)
```

The first engine created this way installs WasmKit's handlers for `SIGSEGV` and `SIGBUS`. They stay
installed for the life of the process. A signal that isn't a fault in a guest's guard pages is
passed on to the handler that was installed before WasmKit's.

If guard pages can't be used, the engine checks bounds in software instead. This happens on other
platforms, in AddressSanitizer builds, with the `token` threading model, or when the handlers can't
be installed (for example, while a ``ProcessSignalRegistration`` holds the signals). The engine's
configuration reports the strategy actually in use:

```swift
let checking = engine.configuration.memoryBoundsChecking
if checking.usesGuardPages {
    // Guard pages are active: shared memories can be created.
}
```

> Important: Anything that installs a `SIGSEGV` or `SIGBUS` handler after WasmKit's must pass
> unhandled signals on to it. Otherwise guest out-of-bounds accesses crash the process. If you can't
> guarantee that, use one of the explicit policies below.

> Note: On Apple platforms, the kernel reports a fault as a Mach exception before it becomes a
> signal. Crash reporters that listen for Mach exceptions on the task therefore see guest
> out-of-bounds accesses before any signal handler, whatever the installation order, and may
> report them as crashes. A future version of the automatic policy may use Mach exceptions on these
> platforms to handle guest faults first.

## Control registration with a process signal registration

Use ``EngineConfiguration/MemoryBoundsChecking/FaultHandling/useRegistration(_:)`` when the timing
or order of handler installation matters. For example, you might install WasmKit's handler after a
crash reporter that uses signals, so that WasmKit sees faults first and passes everything else to
the reporter. Or a plugin that embeds WasmKit might remove the handler before it is unloaded.

``ProcessSignalRegistration/install()`` installs the handlers and returns a handle. Engines that use
the handle keep it in use until they are deallocated:

```swift
// Install after the crash reporter, so that WasmKit
// forwards other faults to it.
CrashReporter.start()
let registration = try ProcessSignalRegistration.install()

do {
    let configuration = EngineConfiguration(
        memoryBoundsChecking: .guardPages(
            faultHandling: .useRegistration(registration)
        )
    )
    let engine = try Engine(configuration: configuration)
    let store = Store(engine: engine)
    // Instantiate modules and call functions as usual.
}

// Once every engine, store and instance using it is gone:
try registration.uninstall()
```

``ProcessSignalRegistration/uninstall()`` restores the handlers that were in place before
``ProcessSignalRegistration/install()``. It reports problems rather than guessing:

- ``ProcessSignalRegistration/RegistrationError/inUse``: an engine still uses the registration.
- ``ProcessSignalRegistration/RegistrationError/handlerReplaced(signal:)``: another component has
  installed its own handler over WasmKit's since. Nothing is restored, so that component's handler
  stays in place.
- ``ProcessSignalRegistration/RegistrationError/systemCallFailed(signal:errno:)``: `sigaction` failed.
  Calling ``ProcessSignalRegistration/uninstall()`` again retries.

Only one set of WasmKit handlers can be installed at a time. ``ProcessSignalRegistration/install()``
throws ``ProcessSignalRegistration/RegistrationError/alreadyInstalled`` once an automatic engine has
installed its handlers. While a registration is installed, engines with the automatic policy check
bounds in software.

Unlike the automatic policy, an explicit policy never falls back to software checks.
``Engine/init(configuration:interceptor:)`` throws when the configuration can't be honoured, for
example ``ProcessSignalRegistration/RegistrationError/inactive`` for a registration that has been
uninstalled.

## Handle the signals yourself

Use ``EngineConfiguration/MemoryBoundsChecking/FaultHandling/useHostSignalHandler`` when your application
installs its own `SIGSEGV` and `SIGBUS` handler and should stay the only one. WasmKit installs
nothing. Instead, your handler asks ``Engine/tryHandleWasmMemoryFault(signal:info:context:)``
whether the signal is a guest trap:

```swift
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import WasmKit

func handleFault(
    _ signal: CInt,
    _ info: UnsafeMutablePointer<siginfo_t>?,
    _ context: UnsafeMutableRawPointer?
) {
    if Engine.tryHandleWasmMemoryFault(
        signal: signal, info: info, context: context
    ) {
        // A guest trap: return, and the call throws `Trap`.
        return
    }
    // Not a guest trap: your own crash handling.
    reportCrashAndExit(signal)
}

func installFaultHandler() {
    var action = sigaction()
    action.sa_flags = SA_SIGINFO | SA_ONSTACK
    sigemptyset(&action.sa_mask)
    #if canImport(Darwin)
    action.__sigaction_u.__sa_sigaction = handleFault
    #else
    action.__sigaction_handler.sa_sigaction = handleFault
    #endif
    sigaction(SIGSEGV, &action, nil)
    sigaction(SIGBUS, &action, nil)
}

installFaultHandler()
let configuration = EngineConfiguration(
    memoryBoundsChecking: .guardPages(
        faultHandling: .useHostSignalHandler
    )
)
let engine = try Engine(configuration: configuration)
```

Your handler must follow these rules:

- Install it with `SA_SIGINFO` and pass its three arguments to
  ``Engine/tryHandleWasmMemoryFault(signal:info:context:)`` unchanged.
- When that returns `true`, return from the handler normally. It has redirected the interrupted
  thread to WasmKit's trap path, and the kernel resumes the thread there once your handler
  returns, restoring the signal mask and alternate signal stack. Don't call `exit`, `siglongjmp`,
  or any other code that leaves the handler without returning.
- Keep it installed for as long as any engine with this policy runs guest code.

## Faults in host code

Faults in host functions, resource limiter callbacks, and interceptor callbacks are not guest
traps, even when a guest call is in progress further up the stack. With every policy, such a fault
goes to the handler that would see it without WasmKit: your handler with
``EngineConfiguration/MemoryBoundsChecking/FaultHandling/useHostSignalHandler``, and otherwise the
handler that WasmKit's forwards to.

## Topics

### Configuration

- ``EngineConfiguration/MemoryBoundsChecking``
- ``EngineConfiguration/MemoryBoundsChecking/FaultHandling``
- ``EngineConfiguration/MemoryBoundsChecking/usesGuardPages``
- ``Engine/init(configuration:interceptor:)``

### Explicit Registration

- ``ProcessSignalRegistration``

### Host-Owned Handlers

- ``Engine/tryHandleWasmMemoryFault(signal:info:context:)``
