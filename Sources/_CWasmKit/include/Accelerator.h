#ifndef WASMKIT_ACCELERATOR_H
#define WASMKIT_ACCELERATOR_H

// The ABI between the engine and a precompiled accelerator library.
//
// An accelerator holds typed native bodies for guest functions that were
// compiled offline. Nothing in a body is specific to one guest: everything that
// is (callees, globals, addresses) is read from the function's link record,
// which the engine fills when it binds the body to a guest function.

#include <stddef.h>
#include <stdint.h>

/// Bump on any change to the structures below, to the canonical function key or
/// to what a generated body assumes about the engine.
#define WASMKIT_ACCELERATOR_VERSION 2

typedef struct wk_instance wk_instance;
typedef union wk_link wk_link;

/// What the engine runs for a function the accelerator has no body for.
typedef struct {
    /// The function's first handler slot.
    uint64_t *WASMKIT_NULLABLE code;
    /// The frame's initial constants and locals, addressed like the frame.
    const uint8_t *WASMKIT_NULLABLE frame_init_anchor;
    int64_t frame_init_offset;
    uint64_t function;
    uint32_t entry_offset;
    uint32_t max_stack_height;
} wk_vm_target;

/// One word of a link record. Word 0 is always the native code to call.
union wk_link {
    void (*WASMKIT_NULLABLE code)(void);
    const wk_link *WASMKIT_NULLABLE target;
    uint64_t *WASMKIT_NULLABLE global;
    const wk_vm_target *WASMKIT_NULLABLE vm;
    uint64_t bits;
};

/// A function without a native body has a record of `{adapter, index, vm}`.
enum { WK_RECORD_INDEX = 1, WK_RECORD_VM = 2, WK_FALLBACK_RECORD_WORDS = 3 };

typedef struct {
    const wk_link *WASMKIT_NULLABLE record;
    uint64_t type;
} wk_table_entry;

enum {
    WK_TRAP_PROPAGATE = 1,  // The engine already recorded the error.
    WK_TRAP_UNREACHABLE,
    WK_TRAP_MEMORY,
    WK_TRAP_INDIRECT,  // `trap_detail` is {element index, expected type}.
    WK_TRAP_STACK,
    WK_TRAP_DIVIDE_BY_ZERO,
    WK_TRAP_OVERFLOW,
    WK_TRAP_CONVERSION,
};

struct wk_instance {
    uint8_t *WASMKIT_NULLABLE memory;
    uint64_t memory_size;
    const wk_table_entry *WASMKIT_NULLABLE table;
    uint64_t table_count;
    /// The lowest native stack address a body may run at.
    uintptr_t stack_limit;

    /// Innermost native activation: where traps unwind to, and the VM frame it
    /// was entered with. VM frames for nested calls go above `sp`.
    void *WASMKIT_NULLABLE *WASMKIT_NULLABLE unwind;
    uint64_t *WASMKIT_NULLABLE sp;
    void *WASMKIT_NULLABLE state;
    int32_t trap;
    int32_t returned;
    uint64_t trap_detail[2];

    /// The code a nested VM call returns to: `{resume handler, this instance}`.
    uint64_t resume[2];
    /// Counts writes to the guest table, which `table` mirrors.
    const uint64_t *WASMKIT_NULLABLE table_epoch;
    uint64_t mirrored_epoch;
    /// Offset of the VM stack's end within `state`.
    uint64_t stack_end_offset;

    void *WASMKIT_NULLABLE host;
    /// Binds function `index`. Returns its native record, or the fallback record
    /// after preparing the VM code. Returns NULL with an error recorded.
    const wk_link *WASMKIT_NULLABLE (*WASMKIT_NULLABLE resolve)(wk_instance *WASMKIT_NONNULL, uint64_t index);
    /// Calls a function the VM cannot be entered for directly, such as an
    /// import. `slots` holds the arguments and receives the result.
    int32_t (*WASMKIT_NULLABLE call_host)(wk_instance *WASMKIT_NONNULL, uint64_t index, uint64_t *WASMKIT_NONNULL slots);
    /// Returns what `memory.grow` does, or -2 with an error recorded.
    int64_t (*WASMKIT_NULLABLE grow)(wk_instance *WASMKIT_NONNULL, uint32_t pages);
    void (*WASMKIT_NULLABLE sync_table)(wk_instance *WASMKIT_NONNULL);
    /// Records the error for a trap raised in native code.
    void (*WASMKIT_NULLABLE raise)(
        wk_instance *WASMKIT_NONNULL, int32_t trap, void *WASMKIT_NONNULL state,
        uint64_t *WASMKIT_NONNULL sp, void *WASMKIT_NULLABLE pc);

    uint64_t vm_calls;
    uint64_t entries;
};

/// Index entry. Code offsets are relative to the address of the field that holds
/// them, so the index needs no relocation. Entries are sorted by key.
typedef struct {
    uint64_t key[2];
    /// A body, or for a signature key the call adapter.
    int32_t code;
    /// A body's link words after word 0, or for a signature key the entry thunk.
    int32_t extra;
} wk_accelerator_entry;

/// Which constants of the functions with one shape are addresses. Sorted by key.
typedef struct {
    uint64_t key;
    uint32_t first_site;
    uint32_t site_count;
} wk_accelerator_shape;

/// Exported as `wk_accelerator`.
typedef struct {
    uint32_t version;
    uint32_t convention;
    uint32_t instance_size;
    uint32_t reserved;
    uint64_t count;
    const wk_accelerator_entry *WASMKIT_NONNULL entries;
    uint64_t shape_count;
    const wk_accelerator_shape *WASMKIT_NONNULL shapes;
    const uint32_t *WASMKIT_NONNULL sites;
    /// The handler that enters native code from the VM. Its operands are
    /// `{instance, record, thunk, entry offset, cross-instance return}`.
    uint64_t enter;
    /// The handler that a nested VM call returns to.
    uint64_t resume;
} wk_accelerator_info;

/// The first 128 bits of the SHA-256 digest of `length` bytes.
void wasmkit_accelerator_key(const uint8_t *WASMKIT_NULLABLE bytes, size_t length, uint64_t key[WASMKIT_NONNULL 2]);

#endif
