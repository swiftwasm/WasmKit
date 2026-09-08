#include "_CWasmKit.h"

int
wasmkit_address_sanitizer_enabled(void)
{
    return WASMKIT_ADDRESS_SANITIZER_ENABLED;
}

#if WASMKIT_USE_DIRECT_THREADED_CODE
// See the declaration in _CWasmKit.h for why this trampoline must be compiled
// by Clang instead of being a `static inline` function inlined into Swift.
void wasmkit_tc_start(
    wasmkit_tc_exec exec, Sp sp, Pc pc, Md md, Ms ms, void *WASMKIT_NULLABLE state
) {
    // A fresh handler chain always starts where the accumulators are dead by
    // construction (a function entry, a `catch` landing pad, a host-call
    // re-entry), so they start at zero. See the typedef in _CWasmKit.h.
    exec(sp, pc, md, ms, 0, 0.0, state);
}
#endif
