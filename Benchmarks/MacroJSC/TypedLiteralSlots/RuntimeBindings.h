// Experimental whole-AOT replay binder. Include after defining the guest
// record table, its length, and its identity. The catalog and binding file
// come from the trusted benchmark builder after exact body matching.
// A successful binding is immutable for the lifetime of the replay process.
#include <dlfcn.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    const wk_guest_link *guest;
    void (*code)(void);
    uint32_t length;
    void *words;
} wk_pending_link;

static pthread_once_t wk_bind_once = PTHREAD_ONCE_INIT;
static int wk_bind_ready;
static size_t wk_installed_bindings;
static void *wk_frozen_donor;

size_t wk_aot_bound_count(void) {
    return wk_installed_bindings;
}

static void wk_install_bindings(void) {
    const char *path = getenv("WK_TYPED_RECORDS");
    const char *library = getenv("WK_TYPED_LIBRARY");
    if (!path && !library) {
        wk_bind_ready = 1;
        return;
    }
    if (!path || !library) return;

    FILE *input = fopen(path, "rb");
    if (!input) return;
    unsigned char magic[5];
    unsigned char guest_stamp[64];
    unsigned char donor_stamp[64];
    uint32_t count;
    if (fread(magic, sizeof(magic), 1, input) != 1 || memcmp(magic, "WKRB", sizeof(magic) - 1) ||
        (magic[4] != 1 && magic[4] != 2) ||
        fread(guest_stamp, sizeof(guest_stamp), 1, input) != 1 ||
        memcmp(guest_stamp, wk_guest_stamp, sizeof(guest_stamp)) ||
        fread(donor_stamp, sizeof(donor_stamp), 1, input) != 1 ||
        fread(&count, sizeof(count), 1, input) != 1 || count > wk_guest_record_count) {
        fclose(input);
        return;
    }
    wk_pending_link *links = calloc(count, sizeof(*links));
    if (!links) {
        fclose(input);
        return;
    }

    const size_t word_size = magic[4] == 2 ? sizeof(uint64_t) : sizeof(int32_t);
    _Static_assert(sizeof(wk_link) == sizeof(uint64_t), "unsupported link slot");
    size_t prepared = 0;
    int library_held = 0;
    wk_frozen_donor = dlopen(library, RTLD_LOCAL | RTLD_NOW);
    if (!wk_frozen_donor) goto finish;
    const char *catalog = dlsym(wk_frozen_donor, "wk_frozen_catalog_id");
    if (!catalog || strlen(catalog) != sizeof(donor_stamp) ||
        memcmp(donor_stamp, catalog, sizeof(donor_stamp))) goto finish;

    for (uint32_t row = 0; row < count; ++row) {
        uint32_t shape[3];
        if (fread(shape, sizeof(shape), 1, input) != 1) goto finish;
        uint32_t id = shape[0], words = shape[1], symbol = shape[2];
        if (id >= wk_guest_record_count) goto finish;
        const wk_guest_link *guest = &wk_guest_records[id];
        if (!guest->record || words > guest->words ||
            (magic[4] == 1 && words && words != guest->words)) goto finish;
        if (prepared && links[prepared - 1].guest >= guest) goto finish;

        char name[48];
        snprintf(name, sizeof(name), "wk_frozen_%u", symbol);
        void (*code)(void) = (void (*)(void))dlsym(wk_frozen_donor, name);
        if (!code) goto finish;
        void *values = NULL;
        if (words) {
            values = calloc(words, word_size);
            if (!values) goto finish;
        }
        links[prepared++] = (wk_pending_link){guest, code, words, values};
        if (words && fread(values, word_size, words, input) != words) goto finish;
    }
    if (fgetc(input) != EOF || ferror(input)) goto finish;

    // Publish after validating the entire binding file.
    for (size_t i = 0; i < prepared; ++i) {
        wk_pending_link entry = links[i];
        wk_link *payload = entry.guest->record + entry.guest->prefix;
        if (entry.length && magic[4] == 2) {
            memcpy(payload, entry.words, entry.length * sizeof(uint64_t));
        } else {
            const int32_t *values = entry.words;
            for (uint32_t j = 0; j < entry.length; ++j) payload[j].number = values[j];
        }
        entry.guest->record[0].code = entry.code;
    }
    library_held = 1;
    wk_installed_bindings = prepared;
    wk_bind_ready = 1;

finish:
    for (size_t i = 0; i < prepared; ++i) free(links[i].words);
    free(links);
    fclose(input);
    if (!library_held && wk_frozen_donor) {
        dlclose(wk_frozen_donor);
        wk_frozen_donor = NULL;
    }
}
