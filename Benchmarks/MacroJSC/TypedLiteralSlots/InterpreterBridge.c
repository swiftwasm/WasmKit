// Preamble for the generated scalar ABI adapters in the typed donor probe.
// The caller keeps the WasmKit instance and its table and global storage
// alive throughout each entry. The interpreter callback refreshes the
// memory base and length before returning to a suspended native frame.
#include "module.h"

typedef int (*wk_vm_call)(void *, uint32_t, uint32_t, uint8_t **, uint64_t *, const uint64_t *, uint64_t *);

typedef struct {
    void *host;
    wk_vm_call call;
} wk_bridge_frame;

typedef void (*wk_array_entry)(wk_instance *, const wk_link *, const uint64_t *, uint64_t *);

_Static_assert(sizeof(wk_link) == sizeof(uint64_t), "unexpected link-word size");

wk_link *wk_bridge_records(size_t count) {
    return calloc(count, sizeof(wk_link));
}

void wk_bridge_set_number(wk_link *record, size_t slot, int32_t value) {
    record[slot].number = value;
}

void wk_bridge_set_bits(wk_link *record, size_t slot, uint64_t bits) {
    memcpy(&record[slot], &bits, sizeof(bits));
}

void wk_bridge_set_target(wk_link *record, size_t slot, const wk_link *target) {
    record[slot].target = target;
}

void wk_bridge_set_code(wk_link *record, void (*code)(void)) {
    record[0].code = code;
}

wk_table_entry *wk_bridge_table(size_t count) {
    return calloc(count, sizeof(wk_table_entry));
}

void wk_bridge_set_table(wk_table_entry *table, size_t slot, const wk_link *entry, int32_t type) {
    table[slot] = (wk_table_entry){entry, type};
}

static void wk_bridge_interpret(wk_instance *ctx, const wk_link *self,
    const uint64_t *arguments, uint64_t *result) {
    wk_bridge_frame *frame = ctx->opaque;
    if (frame->call(frame->host, (uint32_t)self[1].number, ctx->depth,
        &ctx->memory, &ctx->memory_size, arguments, result)) wk_trap(ctx, WK_IMPORT);
}
