#ifndef WASMKIT__CWASMKIT_H
#define WASMKIT__CWASMKIT_H

#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>

#include "Platform.h"

// MARK: - Hardware Atomic Operations for Wasm Shared Memory

#if __BYTE_ORDER__ != __ORDER_LITTLE_ENDIAN__
#error "WasmKit atomic operations only support little-endian platforms"
#endif

#define WASMKIT_DEFINE_ATOMICS(WIDTH, CTYPE) \
static inline CTYPE wasmkit_atomic_load_##WIDTH(const void *WASMKIT_NONNULL ptr) { \
    return __atomic_load_n((const CTYPE *)ptr, __ATOMIC_SEQ_CST); \
} \
static inline void wasmkit_atomic_store_##WIDTH(void *WASMKIT_NONNULL ptr, CTYPE val) { \
    __atomic_store_n((CTYPE *)ptr, val, __ATOMIC_SEQ_CST); \
} \
static inline CTYPE wasmkit_atomic_rmw_add_##WIDTH(void *WASMKIT_NONNULL ptr, CTYPE val) { \
    return __atomic_fetch_add((CTYPE *)ptr, val, __ATOMIC_SEQ_CST); \
} \
static inline CTYPE wasmkit_atomic_rmw_sub_##WIDTH(void *WASMKIT_NONNULL ptr, CTYPE val) { \
    return __atomic_fetch_sub((CTYPE *)ptr, val, __ATOMIC_SEQ_CST); \
} \
static inline CTYPE wasmkit_atomic_rmw_and_##WIDTH(void *WASMKIT_NONNULL ptr, CTYPE val) { \
    return __atomic_fetch_and((CTYPE *)ptr, val, __ATOMIC_SEQ_CST); \
} \
static inline CTYPE wasmkit_atomic_rmw_or_##WIDTH(void *WASMKIT_NONNULL ptr, CTYPE val) { \
    return __atomic_fetch_or((CTYPE *)ptr, val, __ATOMIC_SEQ_CST); \
} \
static inline CTYPE wasmkit_atomic_rmw_xor_##WIDTH(void *WASMKIT_NONNULL ptr, CTYPE val) { \
    return __atomic_fetch_xor((CTYPE *)ptr, val, __ATOMIC_SEQ_CST); \
} \
static inline CTYPE wasmkit_atomic_rmw_xchg_##WIDTH(void *WASMKIT_NONNULL ptr, CTYPE val) { \
    return __atomic_exchange_n((CTYPE *)ptr, val, __ATOMIC_SEQ_CST); \
} \
static inline _Bool wasmkit_atomic_cmpxchg_##WIDTH( \
    void *WASMKIT_NONNULL ptr, CTYPE *WASMKIT_NONNULL expected, CTYPE desired \
) { \
    return __atomic_compare_exchange_n( \
        (CTYPE *)ptr, expected, desired, 0, \
        __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST); \
}

WASMKIT_DEFINE_ATOMICS(8,  uint8_t)
WASMKIT_DEFINE_ATOMICS(16, uint16_t)
WASMKIT_DEFINE_ATOMICS(32, uint32_t)
WASMKIT_DEFINE_ATOMICS(64, uint64_t)
#undef WASMKIT_DEFINE_ATOMICS

static inline void wasmkit_atomic_fence(void) {
    __atomic_thread_fence(__ATOMIC_SEQ_CST);
}

// MARK: - Execution Parameters
// See ExecutionContext.swift for more information about each execution
// parameter.
typedef uint64_t *WASMKIT_NONNULL Sp;
typedef void *WASMKIT_NULLABLE Pc;
typedef void *WASMKIT_NULLABLE Md;
// NOTE: `uintptr_t`, not `size_t`: they have the same representation, but Swift's
// ClangImporter maps `size_t` to `Int` and `uintptr_t` to `UInt`, and `Ms` must be
// unsigned on the Swift side so that a bounds check is a single unsigned compare.
typedef uintptr_t Ms;

#include "TrapGuard.h"

/// Returns `p` unchanged, but opaquely: the optimizer has to treat the result
/// as coming out of an instruction it knows nothing about.
///
/// Emits no machine code. The `"+r"` constraint ties the output to the input,
/// so the register allocator satisfies it with the register the value is
/// already in and the empty template assembles to nothing.
///
/// It exists for one reason: to keep a guest conditional branch a real machine
/// branch. Every `br_if*` handler chooses between two code slots -- the branch
/// target and the next instruction -- and both choices are a couple of cheap
/// pointer additions, so SimplifyCFG if-converts the whole handler into
/// `csel`/`select` and leaves an indirect dispatch whose target is *data*
/// (`_fastPath`'s 2000:1 branch weights do not stop it; the fold happens at IR
/// level and the metadata is simply carried onto the `select`). That is the
/// shape the wasmi 2.0 post measures a 30-50% regression from, and it is what
/// the Apple guide's 5.4.5 argues against for a predictable condition. A
/// `volatile` asm is not speculatable, so putting one on the taken arm's target
/// makes the arm unhoistable and the branch survives -- see
/// `InstructionImmediate.branchTarget(_:from:)`.
static inline void *WASMKIT_NONNULL wasmkit_opaque_pointer(void *WASMKIT_NONNULL p) {
// Restricted to the register machines the direct-threaded interpreter runs on.
// Everywhere else (wasm32, and any compiler without GNU-style asm) this is the
// identity and the branch may be if-converted -- correct either way, and those
// targets use token threading, whose dispatch is a switch rather than an
// indirect tail call.
#if (defined(__GNUC__) || defined(__clang__))                                  \
    && (defined(__aarch64__) || defined(__x86_64__) || defined(__i386__)       \
        || defined(__arm__))
    __asm__ volatile("" : "+r"(p));
#endif
    return p;
}


#if WASMKIT_USE_DIRECT_THREADED_CODE
/// The function type for executing a single instruction and transitioning to
/// the next instruction by tail calling. `swiftasync` calling convention is
/// used to keep `state` in the context register and to force tail calling.
///
/// See https://clang.llvm.org/docs/AttributeReference.html#swiftasynccall for
/// more information about `swiftasynccall`.
///
/// `ireg`/`freg` are the accumulators (issue 012): one 64-bit integer and one
/// double handed straight from a producing handler to the consuming one instead
/// of through a frame slot. They are *dead* at every call, trap, host call,
/// exception edge and label -- the translator materializes the value into its
/// slot before all of those -- so a handler that does not use them forwards the
/// incoming values unchanged, and a handler that starts or resumes a chain (or
/// that has a real `bl` in it, where `swifttailcc` would otherwise force a
/// spill: `x4`/`d0` are not callee-saved) passes zero.
typedef SWIFT_CC(swiftasync) void (* WASMKIT_NONNULL wasmkit_tc_exec)(
    uint64_t *WASMKIT_NONNULL sp, Pc, Md, Ms, uint64_t ireg, double freg,
    SWIFT_CONTEXT void *WASMKIT_NULLABLE state);

/// Declares two accumulator values that the handler about to be tail-called is
/// guaranteed not to read.
///
/// The accumulators live in `x4`/`d0`, which `swifttailcc` does *not* preserve
/// across a call, so a trampoline whose body contains a real `bl` (a call, a
/// trap constructor, `memcpy`, a non-inlined helper) would have to spill and
/// reload them just to forward them: 5 to 14 extra instructions, measured, in
/// each of the 59 handlers that have one.
///
/// It does not have to. The accumulator's live range is exactly one dispatch
/// -- the translator emits the `*Acc` form of a producer only when the very
/// next instruction consumes it, and materializes the value into its frame slot
/// (`accToSlot`) before every label, branch edge, call and trapping
/// instruction. So every handler that is not that one consumer receives a value
/// that is already dead, and may hand on anything at all.
///
/// Handing on an *indeterminate* value is what makes that free: the register
/// simply keeps whatever it happened to hold, and the compiler emits nothing.
/// Handing on a constant instead costs two instructions (`mov x4, #0` plus
/// `movi d0, #0`) in every one of those handlers. The self-initialization is
/// the usual way to spell "deliberately indeterminate" in C; the pragma is
/// there because that is also how the compiler spells the warning.
#define WASMKIT_DEAD_ACCUMULATORS(ireg, freg)               \
    _Pragma("clang diagnostic push")                        \
    _Pragma("clang diagnostic ignored \"-Wuninitialized\"") \
    uint64_t ireg = ireg;                                   \
    double freg = freg;                                     \
    _Pragma("clang diagnostic pop")

/// The entry point for executing a direct-threaded interpreter loop.
/// The interpreter loop is implemented as a tail-recursive function that
/// executes a single instruction and transitions to the next instruction by
/// tail calling.
///
/// NOTE: This entry point must be implemented in C for now because of an issue
/// with the ClangImporter that ignores the explicitly specified calling
/// convention and it leads to a miscompilation of the tail call.
/// See https://github.com/swiftlang/swift/issues/69264
///
/// NOTE: It must also be an *out-of-line* function compiled by Clang (defined
/// in _CWasmKit.c) rather than a `static inline` one pulled into the Swift
/// module. `swiftasynccall` lowers to LLVM's `swifttailcc`, whose register mask
/// on AArch64 does *not* preserve x20/x22 (`CSR_..._AAPCS_SwiftTail` subtracts
/// them). When Swift emits the indirect call itself the convention is lost, so
/// the call gets the ordinary AAPCS mask and the Swift caller happily keeps
/// live values in x20/x22 across it -- values the handlers then clobber
/// (`wasmkit_tc_internalCall` uses x22 as a scratch register). Compiling the
/// trampoline with Clang gives the call site the correct mask, so the compiler
/// spills whatever it needs around it.
void wasmkit_tc_start(
    wasmkit_tc_exec exec, Sp sp, Pc pc, Md md, Ms ms, void *WASMKIT_NULLABLE state
);
#endif

int wasmkit_address_sanitizer_enabled(void);

// MARK: - Swift Runtime Functions

struct SwiftError;
#ifdef __cplusplus
extern "C" {
#endif
extern void swift_errorRelease(const struct SwiftError *WASMKIT_NONNULL object);
#ifdef __cplusplus
}
#endif

/// Releases the given Swift error object.
static inline void wasmkit_swift_errorRelease(const void *WASMKIT_NONNULL object) {
#ifdef __cplusplus
    swift_errorRelease(static_cast<const struct SwiftError *WASMKIT_NONNULL>(object));
#else
    swift_errorRelease(object);
#endif
}

#endif // WASMKIT__CWASMKIT_H
