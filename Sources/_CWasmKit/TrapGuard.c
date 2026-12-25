#include "TrapGuard.h"
#include "Platform.h"

#if WASMKIT_MPROTECT_BOUND_CHECKING

#include <pthread.h>
#include <setjmp.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <unistd.h>

typedef struct wasmkit_trap_guard {
  sigjmp_buf env;
  void *md;
  size_t reservation_size;
} wasmkit_trap_guard_t;

static __thread wasmkit_trap_guard_t *wasmkit_current_trap_guard = NULL;

static struct sigaction wasmkit_prev_segv;
static struct sigaction wasmkit_prev_bus;
static bool wasmkit_has_prev_segv = false;
static bool wasmkit_has_prev_bus = false;
static pthread_once_t wasmkit_install_once = PTHREAD_ONCE_INIT;

static void wasmkit_restore_and_reraise(const struct sigaction *prev, int sig) {
  if (prev) {
    sigaction(sig, prev, NULL);
  }
  kill(getpid(), sig);
  // Preserve the conventional shell exit status for signal termination.
  _exit(128 + sig);
}

static void wasmkit_chain_signal(const struct sigaction *prev, int sig,
                                 siginfo_t *info, void *ucontext) {
  if (!prev) {
    wasmkit_restore_and_reraise(NULL, sig);
  }

  if (prev->sa_flags & SA_SIGINFO) {
    if (prev->sa_sigaction) {
      prev->sa_sigaction(sig, info, ucontext);
      return;
    }
  } else {
    if (prev->sa_handler == SIG_IGN) {
      return;
    }
    if (prev->sa_handler == SIG_DFL) {
      wasmkit_restore_and_reraise(prev, sig);
    }
    if (prev->sa_handler) {
      prev->sa_handler(sig);
      return;
    }
  }

  wasmkit_restore_and_reraise(prev, sig);
}

// MARK: - Lazily initialized data

#include <errno.h>
#include <stdatomic.h>
#include <string.h>
#include <sys/mman.h>

#define WASMKIT_LAZY_DATA_MAX_REGIONS 64

// The regions, and the fields of each that change, are guarded by one lock,
// which the signal handler takes as well. It is a spin lock because nothing
// else is safe to wait on in a signal handler, and it is held for the time of
// a `mprotect` and a copy.
static wasmkit_lazy_data_t *wasmkit_lazy_data_regions[WASMKIT_LAZY_DATA_MAX_REGIONS];
static atomic_size_t wasmkit_lazy_data_region_count = 0;
static atomic_flag wasmkit_lazy_data_lock = ATOMIC_FLAG_INIT;
static atomic_uintptr_t wasmkit_lazy_data_lock_owner = 0;

static uintptr_t wasmkit_lazy_data_self(void) {
  // Its address identifies the thread, and reading it is safe in a signal handler.
  static __thread char self;
  return (uintptr_t)&self;
}

/// Returns false if the thread holds the lock already: it faulted while
/// initializing a chunk, which no second attempt would get past.
static bool wasmkit_lazy_data_acquire(void) {
  uintptr_t self = wasmkit_lazy_data_self();
  if (atomic_load_explicit(&wasmkit_lazy_data_lock_owner, memory_order_relaxed) == self) {
    return false;
  }
  while (atomic_flag_test_and_set_explicit(&wasmkit_lazy_data_lock, memory_order_acquire)) {
#if defined(__x86_64__) || defined(__i386__)
    __builtin_ia32_pause();
#endif
  }
  atomic_store_explicit(&wasmkit_lazy_data_lock_owner, self, memory_order_relaxed);
  return true;
}

static void wasmkit_lazy_data_release(void) {
  atomic_store_explicit(&wasmkit_lazy_data_lock_owner, 0, memory_order_relaxed);
  atomic_flag_clear_explicit(&wasmkit_lazy_data_lock, memory_order_release);
}

static inline bool wasmkit_lazy_data_is_present(const wasmkit_lazy_data_t *region, size_t chunk) {
  return (region->present[chunk / 64] >> (chunk % 64)) & 1;
}

/// Makes the chunks `first..<end`, none of which is present, accessible and
/// copies their contents into them.
static bool wasmkit_lazy_data_fill(wasmkit_lazy_data_t *region, size_t first, size_t end) {
  uint64_t from = region->start + ((uint64_t)first << region->chunk_shift);
  uint64_t to = region->start + ((uint64_t)end << region->chunk_shift);
  if (mprotect(region->base + from, to - from, PROT_READ | PROT_WRITE) != 0) {
    return false;
  }
#if defined(__linux__)
  // The copy writes nearly all of the range: have its pages made present at
  // once instead of by a fault each. MADV_POPULATE_WRITE, since Linux 5.14;
  // not every libc declares it, and older kernels refuse it, which is fine.
  (void)madvise(region->base + from, to - from, 23);
#endif
  // The first segment that ends after `from`.
  size_t low = 0, high = region->segment_count;
  while (low < high) {
    size_t middle = low + (high - low) / 2;
    const wasmkit_lazy_data_segment_t *segment = &region->segments[middle];
    if (segment->offset + segment->length <= from) {
      low = middle + 1;
    } else {
      high = middle;
    }
  }
  for (size_t i = low; i < region->segment_count; i++) {
    const wasmkit_lazy_data_segment_t *segment = &region->segments[i];
    if (segment->offset >= to) break;
    uint64_t copy_from = segment->offset > from ? segment->offset : from;
    uint64_t segment_end = segment->offset + segment->length;
    uint64_t copy_to = segment_end < to ? segment_end : to;
    memcpy(region->base + copy_from, segment->bytes + (copy_from - segment->offset), copy_to - copy_from);
  }
  for (size_t chunk = first; chunk < end; chunk++) {
    region->present[chunk / 64] |= (uint64_t)1 << (chunk % 64);
  }
  region->absent_count -= end - first;
  return true;
}

/// Fills the absent chunks among `first..<end`. The lock is held.
static bool wasmkit_lazy_data_fill_absent(wasmkit_lazy_data_t *region, size_t first, size_t end) {
  size_t chunk = first;
  while (chunk < end && region->absent_count > 0) {
    if (wasmkit_lazy_data_is_present(region, chunk)) {
      chunk++;
      continue;
    }
    size_t run_end = chunk + 1;
    while (run_end < end && !wasmkit_lazy_data_is_present(region, run_end)) run_end++;
    if (!wasmkit_lazy_data_fill(region, chunk, run_end)) {
      return false;
    }
    chunk = run_end;
  }
  return true;
}

static void wasmkit_install_signal_handlers_once(void);

bool wasmkit_lazy_data_register(wasmkit_lazy_data_t *region) {
  pthread_once(&wasmkit_install_once, wasmkit_install_signal_handlers_once);
  if (region->end <= region->start) return false;
  if (!wasmkit_lazy_data_acquire()) return false;
  size_t count = atomic_load_explicit(&wasmkit_lazy_data_region_count, memory_order_relaxed);
  bool registered = false;
  if (count < WASMKIT_LAZY_DATA_MAX_REGIONS
      && mprotect(region->base + region->start, region->end - region->start, PROT_NONE) == 0) {
    wasmkit_lazy_data_regions[count] = region;
    atomic_store_explicit(&wasmkit_lazy_data_region_count, count + 1, memory_order_relaxed);
    registered = true;
  }
  wasmkit_lazy_data_release();
  return registered;
}

void wasmkit_lazy_data_unregister(wasmkit_lazy_data_t *region) {
  if (!wasmkit_lazy_data_acquire()) return;
  size_t count = atomic_load_explicit(&wasmkit_lazy_data_region_count, memory_order_relaxed);
  for (size_t i = 0; i < count; i++) {
    if (wasmkit_lazy_data_regions[i] == region) {
      wasmkit_lazy_data_regions[i] = wasmkit_lazy_data_regions[count - 1];
      wasmkit_lazy_data_regions[count - 1] = NULL;
      atomic_store_explicit(&wasmkit_lazy_data_region_count, count - 1, memory_order_relaxed);
      break;
    }
  }
  wasmkit_lazy_data_release();
}

bool wasmkit_lazy_data_materialize(wasmkit_lazy_data_t *region, uint64_t offset, uint64_t length) {
  uint64_t end = offset + length;
  if (length == 0 || end <= region->start || offset >= region->end) return true;
  if (offset < region->start) offset = region->start;
  if (end > region->end) end = region->end;
  size_t first = (size_t)((offset - region->start) >> region->chunk_shift);
  size_t last = (size_t)((end - 1 - region->start) >> region->chunk_shift);
  if (!wasmkit_lazy_data_acquire()) return false;
  bool filled = wasmkit_lazy_data_fill_absent(region, first, last + 1);
  wasmkit_lazy_data_release();
  return filled;
}

/// Gives the chunk at `address` its contents if it belongs to a registered
/// range and has none yet. Returns whether it did, in which case the access
/// that faulted is to be resumed.
static bool wasmkit_lazy_data_handle_fault(uintptr_t address) {
  if (atomic_load_explicit(&wasmkit_lazy_data_region_count, memory_order_relaxed) == 0) return false;
  int saved_errno = errno;
  if (!wasmkit_lazy_data_acquire()) return false;
  bool handled = false;
  size_t count = atomic_load_explicit(&wasmkit_lazy_data_region_count, memory_order_relaxed);
  for (size_t i = 0; i < count; i++) {
    wasmkit_lazy_data_t *region = wasmkit_lazy_data_regions[i];
    uintptr_t start = (uintptr_t)region->base + region->start;
    uintptr_t end = (uintptr_t)region->base + region->end;
    if (address < start || address >= end) continue;
    size_t chunk = (address - start) >> region->chunk_shift;
    if (wasmkit_lazy_data_is_present(region, chunk)) {
      // Another thread got here first, or the fault is not about the contents.
      break;
    }
    handled = wasmkit_lazy_data_fill(region, chunk, chunk + 1);
    if (!handled) {
      // Out of mappings, most likely: one for the whole range needs no new one.
      handled = wasmkit_lazy_data_fill_absent(region, 0, (size_t)((region->end - region->start) >> region->chunk_shift));
    }
    break;
  }
  wasmkit_lazy_data_release();
  errno = saved_errno;
  return handled;
}

static void wasmkit_signal_handler(int sig, siginfo_t *info, void *ucontext) {
  if (info && info->si_addr && wasmkit_lazy_data_handle_fault((uintptr_t)info->si_addr)) {
    return;
  }
  wasmkit_trap_guard_t *guard = wasmkit_current_trap_guard;
  if (guard && guard->md && guard->reservation_size > 0 && info && info->si_addr) {
    uintptr_t base = (uintptr_t)guard->md;
    uintptr_t addr = (uintptr_t)info->si_addr;
    if (addr >= base && addr < base + (uintptr_t)guard->reservation_size) {
      siglongjmp(guard->env, 1);
    }
  }

  if (sig == SIGSEGV && wasmkit_has_prev_segv) {
    wasmkit_chain_signal(&wasmkit_prev_segv, sig, info, ucontext);
    return;
  }
#ifdef SIGBUS
  if (sig == SIGBUS && wasmkit_has_prev_bus) {
    wasmkit_chain_signal(&wasmkit_prev_bus, sig, info, ucontext);
    return;
  }
#endif

  // Preserve the conventional shell exit status for signal termination.
  _exit(128 + sig);
}

static void wasmkit_install_signal_handlers_once(void) {
  struct sigaction action;
  sigemptyset(&action.sa_mask);
  action.sa_sigaction = wasmkit_signal_handler;
  // SA_ONSTACK: use alternate signal stack if available (via sigaltstack),
  // preventing infinite handler recursion when SA_NODEFER is set and
  // the handler itself faults (e.g. due to stack overflow).
  action.sa_flags = SA_SIGINFO | SA_NODEFER | SA_ONSTACK;

  if (sigaction(SIGSEGV, &action, &wasmkit_prev_segv) == 0) {
    wasmkit_has_prev_segv = true;
  }
#ifdef SIGBUS
  if (sigaction(SIGBUS, &action, &wasmkit_prev_bus) == 0) {
    wasmkit_has_prev_bus = true;
  }
#endif
}

bool wasmkit_trap_guard_run(wasmkit_trap_guard_fn fn, void *ctx) {
  pthread_once(&wasmkit_install_once, wasmkit_install_signal_handlers_once);

  wasmkit_trap_guard_t guard;
  guard.md = NULL;
  guard.reservation_size = 0;
  wasmkit_trap_guard_t *previous_guard = wasmkit_current_trap_guard;

  wasmkit_current_trap_guard = &guard;
  int jmp = sigsetjmp(guard.env, 1);
  if (jmp == 0) {
    fn(ctx);
    wasmkit_current_trap_guard = previous_guard;
    return false;
  }

  wasmkit_current_trap_guard = previous_guard;
  return true;
}

void wasmkit_trap_guard_set_current_memory(void *md, size_t reservation_size) {
  wasmkit_trap_guard_t *guard = wasmkit_current_trap_guard;
  if (guard) {
    guard->md = md;
    guard->reservation_size = reservation_size;
  }
}

#else

bool wasmkit_lazy_data_register(wasmkit_lazy_data_t *region) {
  (void)region;
  return false;
}

void wasmkit_lazy_data_unregister(wasmkit_lazy_data_t *region) {
  (void)region;
}

bool wasmkit_lazy_data_materialize(wasmkit_lazy_data_t *region, uint64_t offset, uint64_t length) {
  (void)region;
  (void)offset;
  (void)length;
  return true;
}

bool wasmkit_trap_guard_run(wasmkit_trap_guard_fn fn, void *ctx) {
  fn(ctx);
  return false;
}

void wasmkit_trap_guard_set_current_memory(void *md, size_t reservation_size) {
  (void)md;
  (void)reservation_size;
}

#endif
