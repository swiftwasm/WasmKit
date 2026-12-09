// glibc and musl declare the register indices of x86_64's `mcontext_t` (REG_RIP, REG_RSP) only
// for _GNU_SOURCE, which has to come before the first system header.
#if defined(__linux__) && !defined(_GNU_SOURCE)
#  define _GNU_SOURCE
#endif

#include "TrapGuard.h"
#include "Platform.h"

#if WASMKIT_MPROTECT_BOUND_CHECKING

#include <errno.h>
#include <pthread.h>
#include <setjmp.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <unistd.h>
#if defined(__APPLE__)
#  include <sys/ucontext.h>
#else
#  include <ucontext.h>
#endif

typedef struct wasmkit_trap_guard {
  sigjmp_buf env;
  void *md;
  size_t reservation_size;
} wasmkit_trap_guard_t;

static __thread wasmkit_trap_guard_t *wasmkit_current_trap_guard = NULL;

static pthread_mutex_t registration_lock = PTHREAD_MUTEX_INITIALIZER;
static const int signals[] = {SIGSEGV, SIGBUS};
static struct sigaction previous_actions[2];
static bool installed[2];
/// Whether the handlers were installed for engines with automatic signal
/// handling. They stay installed for the life of the process.
static bool installed_automatically;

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

/// Where a thread that faulted in a guard page resumes: it jumps back to its trap guard's
/// `sigsetjmp`, which then reports the trap.
///
/// The signal handler doesn't jump there itself. Leaving a handler by `siglongjmp` skips the
/// kernel's return from the signal, which is what restores the thread's signal mask and, on
/// Darwin, marks it as off its alternate signal stack; `siglongjmp` does those only for a
/// `sigsetjmp` that saved the mask, which costs two system calls on every entry into the guest.
/// So the handler instead points the interrupted thread's context here and returns: the kernel
/// restores the mask and the signal stack as they were at the fault, and the thread continues
/// here, on its own stack, as if this had been called from the faulting instruction. The frames
/// between this and the trap guard are abandoned, as a jump from the handler abandoned them.
__attribute__((noreturn, noinline))
static void wasmkit_trap_guard_land(void) {
  siglongjmp(wasmkit_current_trap_guard->env, 1);
}

/// Makes the thread that took the signal described by `ucontext` resume at
/// `wasmkit_trap_guard_land` when the handler returns.
static void wasmkit_resume_at_landing(void *ucontext) {
  ucontext_t *context = (ucontext_t *)ucontext;
  uintptr_t landing = (uintptr_t)&wasmkit_trap_guard_land;
#if defined(__APPLE__) && defined(__aarch64__)
  // Through the macro, which signs the address where the process uses pointer authentication.
  __darwin_arm_thread_state64_set_pc_fptr(context->uc_mcontext->__ss, (void *)landing);
#elif defined(__APPLE__) && defined(__x86_64__)
  // A function expects the stack 16-byte aligned before the call pushed its return address.
  context->uc_mcontext->__ss.__rsp = (context->uc_mcontext->__ss.__rsp & ~(uint64_t)15) - 8;
  context->uc_mcontext->__ss.__rip = landing;
#elif defined(__linux__) && defined(__aarch64__)
  context->uc_mcontext.pc = landing;
#elif defined(__linux__) && defined(__x86_64__)
  context->uc_mcontext.gregs[REG_RSP] = (context->uc_mcontext.gregs[REG_RSP] & ~(greg_t)15) - 8;
  context->uc_mcontext.gregs[REG_RIP] = (greg_t)landing;
#else
#  error "WASMKIT_MPROTECT_BOUND_CHECKING needs a way to resume a signalled thread elsewhere here"
#endif
}

bool wasmkit_try_handle_memory_fault(int sig, const void *raw_info, void *ucontext) {
  const siginfo_t *info = raw_info;
  wasmkit_trap_guard_t *guard = wasmkit_current_trap_guard;
  if ((sig != SIGSEGV && sig != SIGBUS) || !info || !ucontext ||
      info->si_signo != sig || info->si_code <= 0 || !guard || !guard->md) {
    return false;
  }
  uintptr_t base = (uintptr_t)guard->md;
  uintptr_t addr = (uintptr_t)info->si_addr;
  if (addr < base || addr - base >= guard->reservation_size) {
    return false;
  }
  wasmkit_resume_at_landing(ucontext);
  return true;
}

/// The SIGSEGV/SIGBUS handler that `wasmkit_install_trap_handlers` installs: turns a
/// guest's guard-page fault into a trap, and passes anything else to the disposition
/// it replaced.
static void wasmkit_signal_handler(int sig, siginfo_t *info, void *ucontext) {
  if (wasmkit_try_handle_memory_fault(sig, info, ucontext)) {
    return;
  }
  wasmkit_chain_signal(&previous_actions[sig == SIGBUS], sig, info, ucontext);
}

/// Saves the current SIGSEGV and SIGBUS dispositions and replaces both with
/// `wasmkit_signal_handler`. Called with `registration_lock` held and nothing
/// installed. Returns 0, or the errno of a failed `sigaction` with `failed_signal`
/// set, in which case neither disposition is left replaced.
static int install_handlers(int *failed_signal) {
  struct sigaction action = {0};
  sigemptyset(&action.sa_mask);
  action.sa_sigaction = wasmkit_signal_handler;
  action.sa_flags = SA_SIGINFO | SA_NODEFER | SA_ONSTACK;

  // Read both dispositions before publishing our handler. The embedder
  // serializes changes to these signals with other handler owners.
  for (size_t i = 0; i < 2; ++i) {
    if (sigaction(signals[i], NULL, &previous_actions[i]) != 0) {
      *failed_signal = signals[i];
      return errno;
    }
  }
  for (size_t i = 0; i < 2; ++i) {
    if (sigaction(signals[i], &action, NULL) != 0) {
      int error = errno;
      *failed_signal = signals[i];
      // The first action was validated by the kernel and can be restored.
      // A failed rollback would leave a handler with no registration owner.
      if (i != 0 && sigaction(signals[0], &previous_actions[0], NULL) != 0) {
        abort();
      }
      installed[0] = false;
      return error;
    }
    installed[i] = true;
  }
  return 0;
}

int wasmkit_install_trap_handlers(bool automatic, int *failed_signal) {
  *failed_signal = 0;
  pthread_mutex_lock(&registration_lock);
  int error;
  if (installed[0] || installed[1]) {
    error = (automatic && installed_automatically) ? 0 : EALREADY;
  } else {
    error = install_handlers(failed_signal);
    installed_automatically = !error && automatic;
  }
  pthread_mutex_unlock(&registration_lock);
  return error;
}

int wasmkit_uninstall_trap_handlers(int *failed_signal, bool *replaced) {
  *failed_signal = 0;
  *replaced = false;
  pthread_mutex_lock(&registration_lock);
  int error = 0;
  for (size_t i = 0; i < 2; ++i) {
    if (!installed[i]) {
      continue;
    }
    struct sigaction current;
    if (sigaction(signals[i], NULL, &current) != 0) {
      *failed_signal = signals[i];
      error = errno;
      break;
    }
    if (!(current.sa_flags & SA_SIGINFO) || current.sa_sigaction != wasmkit_signal_handler) {
      *failed_signal = signals[i];
      *replaced = true;
      error = EBUSY;
      break;
    }
  }
  if (!error) {
    for (size_t i = 0; i < 2; ++i) {
      if (!installed[i]) {
        continue;
      }
      if (sigaction(signals[i], &previous_actions[i], NULL) != 0) {
        *failed_signal = signals[i];
        error = errno;
        break;
      }
      installed[i] = false;
    }
  }
  pthread_mutex_unlock(&registration_lock);
  return error;
}

bool wasmkit_trap_guard_run(wasmkit_trap_guard_fn fn, void *ctx, void *md,
                            size_t reservation_size) {
  wasmkit_trap_guard_t guard = {.md = md, .reservation_size = reservation_size};
  wasmkit_trap_guard_t *previous_guard = wasmkit_current_trap_guard;
  bool trapped;
  if (sigsetjmp(guard.env, 0) == 0) {
    wasmkit_current_trap_guard = &guard;
    fn(ctx);
    trapped = false;
  } else {
    trapped = true;
  }
  wasmkit_current_trap_guard = previous_guard;
  return trapped;
}

void *wasmkit_trap_guard_suspend(void) {
  wasmkit_trap_guard_t *guard = wasmkit_current_trap_guard;
  wasmkit_current_trap_guard = NULL;
  return guard;
}

void wasmkit_trap_guard_resume(void *guard) {
  wasmkit_current_trap_guard = guard;
}

void wasmkit_trap_guard_set_current_memory(void *md, size_t reservation_size) {
  wasmkit_trap_guard_t *guard = wasmkit_current_trap_guard;
  if (guard) {
    guard->md = md;
    guard->reservation_size = reservation_size;
  }
}

#else

bool wasmkit_trap_guard_run(wasmkit_trap_guard_fn fn, void *ctx, void *md,
                            size_t reservation_size) {
  (void)md;
  (void)reservation_size;
  fn(ctx);
  return false;
}

void wasmkit_trap_guard_set_current_memory(void *md, size_t reservation_size) {
  (void)md;
  (void)reservation_size;
}

void *wasmkit_trap_guard_suspend(void) { return NULL; }
void wasmkit_trap_guard_resume(void *guard) { (void)guard; }

bool wasmkit_try_handle_memory_fault(int sig, const void *info, void *context) {
  (void)sig;
  (void)info;
  (void)context;
  return false;
}

int wasmkit_install_trap_handlers(bool automatic, int *failed_signal) {
  (void)automatic;
  *failed_signal = 0;
  return -1;
}

int wasmkit_uninstall_trap_handlers(int *failed_signal, bool *replaced) {
  *failed_signal = 0;
  *replaced = false;
  return -1;
}

#endif
