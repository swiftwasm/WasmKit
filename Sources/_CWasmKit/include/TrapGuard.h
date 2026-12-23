#ifndef WASMKIT_TRAP_GUARD_H
#define WASMKIT_TRAP_GUARD_H

#include <stddef.h>
#include <stdbool.h>

#include "Platform.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef void (*wasmkit_trap_guard_fn)(void *WASMKIT_NULLABLE ctx);

/// Runs `fn(ctx)` while converting SIGSEGV/SIGBUS faults inside the current
/// linear-memory reserved range into a non-local return.
///
/// `md` and `reservation_size` describe the memory the guest starts with: a
/// fault at an address in `[md, md + reservation_size)` is a trap. Use
/// `wasmkit_trap_guard_set_current_memory` when the guest switches memories.
/// Guards nest: the enclosing guard on this thread is restored on return.
///
/// Return value:
/// - false: completed normally
/// - true: trapped due to out-of-bounds linear-memory access
bool wasmkit_trap_guard_run(wasmkit_trap_guard_fn WASMKIT_NONNULL fn, void *WASMKIT_NULLABLE ctx,
                            void *WASMKIT_NULLABLE md, size_t reservation_size);

/// Detaches this thread's active trap guard, if any, so that faults in the host
/// code that runs next reach the host's handlers rather than the guest's guard.
///
/// Returns the detached guard. Pass it to `wasmkit_trap_guard_resume` before
/// control returns to the guest.
void *WASMKIT_NULLABLE wasmkit_trap_guard_suspend(void);

/// Makes `guard`, a value returned by `wasmkit_trap_guard_suspend` on this
/// thread, the active trap guard again. `NULL` leaves no guard active.
void wasmkit_trap_guard_resume(void *WASMKIT_NULLABLE guard);

/// Handles a SIGSEGV/SIGBUS that hit this thread's active trap guard.
///
/// Pass the arguments of an `SA_SIGINFO` handler. When the fault is at an address
/// inside the active guard's memory reservation, this redirects `context` so that
/// the thread resumes at the guard and returns true. The handler must then return
/// normally, letting the kernel restore the signal mask and alternate stack.
/// Returns false, changing nothing, for any other signal or fault.
bool wasmkit_try_handle_memory_fault(int sig, const void *WASMKIT_NULLABLE info,
                                      void *WASMKIT_NULLABLE context);

/// Installs WasmKit's SIGSEGV and SIGBUS handlers, chaining to the dispositions
/// they replace for faults that are not guest traps.
///
/// Return value:
/// - 0: installed, or `automatic` and the automatic handlers are already installed
/// - EALREADY: installed by another registration; `failed_signal` is 0
/// - the errno of a failed `sigaction`, with `failed_signal` set; nothing stays installed
/// - -1: guard pages are unavailable in this build
///
/// Automatic installations last for the life of the process.
int wasmkit_install_trap_handlers(bool automatic, int *WASMKIT_NONNULL failed_signal);

/// Restores the dispositions that a non-automatic `wasmkit_install_trap_handlers`
/// replaced.
///
/// Both dispositions are checked first: if either no longer points at WasmKit's
/// handler, nothing is restored, `replaced` is set and EBUSY returned, with the
/// signal in `failed_signal`. A failed `sigaction` returns its errno with
/// `failed_signal` set; signals restored before it stay restored, and calling
/// again retries the rest. Returns 0 once nothing is installed, and -1 when guard
/// pages are unavailable in this build.
int wasmkit_uninstall_trap_handlers(int *WASMKIT_NONNULL failed_signal,
                                    bool *WASMKIT_NONNULL replaced);

/// Updates the currently-active trap guard (if any) with the current memory base
/// and linear-memory reservation size (in bytes).
///
/// Passing `reservation_size == 0` disables handling of faults for the current thread.
void wasmkit_trap_guard_set_current_memory(void *WASMKIT_NULLABLE md, size_t reservation_size);

#ifdef __cplusplus
}
#endif

#endif // WASMKIT_TRAP_GUARD_H
