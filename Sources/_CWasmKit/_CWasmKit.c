#include "_CWasmKit.h"

int
wasmkit_address_sanitizer_enabled(void)
{
    return WASMKIT_ADDRESS_SANITIZER_ENABLED;
}

#if defined(WASMKIT_TC_PROFILE) && WASMKIT_USE_DIRECT_THREADED_CODE
#include <stdio.h>
#include <stdlib.h>

// The dispatch profile that Utilities/fused-sequences.py reads: how often each
// instruction was entered, and from which handler. An open-addressed table.
// Not thread-safe; profile single-threaded programs.
#define PROFILE_CAPACITY ((size_t)1 << 23)
static struct profile_entry {
    const char *name;
    uint64_t handler, next, pc, count;
} *profile;
static size_t profile_used;

static void write_profile(void) {
    const char *path = getenv("WASMKIT_TC_PROFILE");
    FILE *file = path ? fopen(path, "w") : NULL;
    if (!file) return;
    for (size_t i = 0; i < PROFILE_CAPACITY; i++)
        if (profile[i].count)
            fprintf(file, "%s %llx %llx %llx %llu\n", profile[i].name, (unsigned long long)profile[i].handler,
                    (unsigned long long)profile[i].next, (unsigned long long)profile[i].pc,
                    (unsigned long long)profile[i].count);
    fclose(file);
}

void wasmkit_tc_count_dispatch(const char *name, uint64_t handler, uint64_t next, uint64_t pc) {
    if (!profile) {
        profile = calloc(PROFILE_CAPACITY, sizeof(*profile));
        if (!profile) abort();
        atexit(write_profile);
    }
    size_t i = (handler * 31 + pc) * 0x9E3779B97F4A7C15u >> 41;
    while (profile[i].count && (profile[i].handler != handler || profile[i].pc != pc || profile[i].next != next))
        i = (i + 1) % PROFILE_CAPACITY;
    if (!profile[i].count) {
        // Keep the table sparse enough to probe; a program this large is
        // profiled only in part.
        if (profile_used >= PROFILE_CAPACITY / 4 * 3) return;
        profile_used++;
        profile[i].name = name;
        profile[i].handler = handler;
        profile[i].next = next;
        profile[i].pc = pc;
    }
    profile[i].count++;
}
#endif
