#ifndef WASMKIT_TRAP_GUARD_H
#define WASMKIT_TRAP_GUARD_H

#include <stddef.h>
#include <stdbool.h>
#include <stdint.h>

#include "Platform.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef void (*wasmkit_trap_guard_fn)(void *WASMKIT_NULLABLE ctx);

/// Runs `fn(ctx)` while converting SIGSEGV/SIGBUS faults inside the current
/// linear-memory reserved range into a non-local return.
///
/// Return value:
/// - false: completed normally
/// - true: trapped due to out-of-bounds linear-memory access
bool wasmkit_trap_guard_run(wasmkit_trap_guard_fn WASMKIT_NONNULL fn, void *WASMKIT_NULLABLE ctx);

/// Updates the currently-active trap guard (if any) with the current memory base
/// and linear-memory reservation size (in bytes).
///
/// Passing `reservation_size == 0` disables handling of faults for the current thread.
void wasmkit_trap_guard_set_current_memory(void *WASMKIT_NULLABLE md, size_t reservation_size);

/// A run of bytes that a lazily initialized range of a linear memory starts out with.
typedef struct wasmkit_lazy_data_segment {
  /// Where the bytes go, in bytes from the start of the memory.
  uint64_t offset;
  uint64_t length;
  const uint8_t *WASMKIT_NULLABLE bytes;
} wasmkit_lazy_data_segment_t;

/// A range of a linear memory whose initial contents are written when they
/// are first accessed, a chunk at a time.
///
/// The range is kept inaccessible, so the first access to a chunk faults; the
/// signal handler of the trap guard then makes the chunk accessible, copies
/// the segments that overlap it, and resumes the access. Whoever passes
/// pointers into the memory to the kernel, which does not raise that signal,
/// calls `wasmkit_lazy_data_materialize` on them first.
typedef struct wasmkit_lazy_data {
  uint8_t *WASMKIT_NONNULL base;
  /// The range, in bytes from `base`. Both ends are multiples of the chunk size.
  uint64_t start;
  uint64_t end;
  /// Sorted by `offset`, not overlapping, all inside the range.
  const wasmkit_lazy_data_segment_t *WASMKIT_NONNULL segments;
  size_t segment_count;
  /// One bit per chunk of the range, set once the chunk has its contents.
  uint64_t *WASMKIT_NONNULL present;
  /// The number of chunks whose bit is clear.
  size_t absent_count;
  unsigned chunk_shift;
} wasmkit_lazy_data_t;

/// Makes the range inaccessible and starts initializing it on access.
/// Returns false, leaving the memory as it is, where that is not possible.
bool wasmkit_lazy_data_register(wasmkit_lazy_data_t *WASMKIT_NONNULL region);

/// Stops handling accesses to the range. To be called before the memory is unmapped.
void wasmkit_lazy_data_unregister(wasmkit_lazy_data_t *WASMKIT_NONNULL region);

/// Gives the chunks that overlap `length` bytes at `offset` from the base of
/// the memory their contents. Returns false if the memory could not be made accessible.
bool wasmkit_lazy_data_materialize(wasmkit_lazy_data_t *WASMKIT_NONNULL region, uint64_t offset, uint64_t length);

#ifdef __cplusplus
}
#endif

#endif // WASMKIT_TRAP_GUARD_H
