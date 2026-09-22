// glibc declares pthread_getattr_np only for GNU sources.
#if defined(__linux__) && !defined(_GNU_SOURCE)
#define _GNU_SOURCE
#endif

#include "_CWasmKit.h"

#if defined(__APPLE__) || defined(__linux__)
#include <pthread.h>
#define WASMKIT_KNOWS_THREAD_STACK 1
#else
#define WASMKIT_KNOWS_THREAD_STACK 0
#endif

#if WASMKIT_KNOWS_THREAD_STACK
// Asking can be expensive (glibc reads /proc/self/maps for the main thread), so ask once per
// thread. A thread's stack does not move.
static __thread uintptr_t wasmkit_thread_stack_low = 0;
static __thread int wasmkit_thread_stack_low_known = 0;
#endif

uintptr_t wasmkit_current_thread_stack_low(void) {
#if WASMKIT_KNOWS_THREAD_STACK
  if (wasmkit_thread_stack_low_known) {
    return wasmkit_thread_stack_low;
  }
  uintptr_t low = 0;
#if defined(__APPLE__)
  pthread_t self = pthread_self();
  low = (uintptr_t)pthread_get_stackaddr_np(self) - pthread_get_stacksize_np(self);
#else
  pthread_attr_t attributes;
  if (pthread_getattr_np(pthread_self(), &attributes) == 0) {
    void *address = NULL;
    size_t size = 0;
    if (pthread_attr_getstack(&attributes, &address, &size) == 0) {
      low = (uintptr_t)address;
    }
    pthread_attr_destroy(&attributes);
  }
#endif
  wasmkit_thread_stack_low = low;
  wasmkit_thread_stack_low_known = 1;
  return low;
#else
  return 0;
#endif
}
