#pragma once
#include <stddef.h>
#include <stdint.h>
typedef struct wkjsc wkjsc;
/// Loads JavaScriptCore from `library` and starts the plugin. Returns NULL and
/// writes a message to `error` on failure.
wkjsc *_Nullable wkjsc_create(const char *_Nonnull library, const char *_Nonnull script,
                              const uint8_t *_Nonnull wasm, size_t size, char *_Nonnull error, size_t error_size);
/// Sends one framed message. The reply is valid until the next call.
const uint8_t *_Nullable wkjsc_pump(wkjsc *_Nonnull, const uint8_t *_Nonnull message, size_t size,
                                    size_t *_Nonnull reply_size, char *_Nonnull error, size_t error_size);
