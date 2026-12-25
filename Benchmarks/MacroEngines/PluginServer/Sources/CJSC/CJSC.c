#include "CJSC.h"
#include <dlfcn.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// The parts of JavaScriptCore's C API used here, loaded with dlopen so that the
// other engines don't pay for loading it.
typedef const void *Ref;
typedef void *Obj;
typedef void (*Free)(void *, void *);
static struct {
    void *(*JSGlobalContextCreate)(void *);
    Ref (*JSStringCreateWithUTF8CString)(const char *);
    size_t (*JSStringGetUTF8CString)(Ref, char *, size_t);
    Ref (*JSEvaluateScript)(void *, Ref, Obj, Ref, int, Ref *);
    Obj (*JSObjectCallAsFunction)(void *, Obj, Obj, size_t, const Ref *, Ref *);
    Obj (*JSObjectMakeArrayBufferWithBytesNoCopy)(void *, void *, size_t, Free, void *, Ref *);
    void *(*JSObjectGetTypedArrayBytesPtr)(void *, Obj, Ref *);
    size_t (*JSObjectGetTypedArrayLength)(void *, Obj, Ref *);
    size_t (*JSObjectGetTypedArrayByteOffset)(void *, Obj, Ref *);
    Ref (*JSValueToStringCopy)(void *, Ref, Ref *);
    void (*JSValueProtect)(void *, Ref);
    void (*JSStringRelease)(Ref);
} js;
struct wkjsc { void *ctx; Obj pump; };

static void describe(void *ctx, Ref exception, char *error, size_t size) {
    Ref text = js.JSValueToStringCopy(ctx, exception, NULL);
    if (text) { js.JSStringGetUTF8CString(text, error, size); js.JSStringRelease(text); }
    else snprintf(error, size, "unknown JavaScript exception");
}
static void keep(void *bytes, void *context) { (void)bytes; (void)context; }

wkjsc *wkjsc_create(const char *library, const char *script, const uint8_t *wasm, size_t size, char *error, size_t error_size) {
    void *handle = dlopen(library, RTLD_NOW | RTLD_LOCAL);
    if (!handle) { snprintf(error, error_size, "%s", dlerror()); return NULL; }
#define LOAD(name) if (!(*(void **)&js.name = dlsym(handle, #name))) { snprintf(error, error_size, "missing %s", #name); return NULL; }
    LOAD(JSGlobalContextCreate) LOAD(JSStringCreateWithUTF8CString) LOAD(JSStringGetUTF8CString) LOAD(JSEvaluateScript)
    LOAD(JSObjectCallAsFunction) LOAD(JSObjectMakeArrayBufferWithBytesNoCopy) LOAD(JSObjectGetTypedArrayBytesPtr)
    LOAD(JSObjectGetTypedArrayLength) LOAD(JSObjectGetTypedArrayByteOffset) LOAD(JSValueToStringCopy) LOAD(JSValueProtect) LOAD(JSStringRelease)
    void *ctx = js.JSGlobalContextCreate(NULL);
    Ref exception = NULL;
    Ref source = js.JSStringCreateWithUTF8CString(script);
    Ref make = js.JSEvaluateScript(ctx, source, NULL, NULL, 1, &exception);
    js.JSStringRelease(source);
    if (exception) { describe(ctx, exception, error, error_size); return NULL; }
    Ref module = js.JSObjectMakeArrayBufferWithBytesNoCopy(ctx, (void *)wasm, size, keep, NULL, &exception);
    Obj pump = exception ? NULL : js.JSObjectCallAsFunction(ctx, (Obj)make, NULL, 1, &module, &exception);
    if (exception) { describe(ctx, exception, error, error_size); return NULL; }
    js.JSValueProtect(ctx, pump);
    wkjsc *self = malloc(sizeof *self);
    *self = (wkjsc){ctx, pump};
    return self;
}

const uint8_t *wkjsc_pump(wkjsc *self, const uint8_t *message, size_t size, size_t *reply_size, char *error, size_t error_size) {
    Ref exception = NULL;
    Ref input = js.JSObjectMakeArrayBufferWithBytesNoCopy(self->ctx, (void *)message, size, keep, NULL, &exception);
    Obj reply = exception ? NULL : js.JSObjectCallAsFunction(self->ctx, self->pump, NULL, 1, &input, &exception);
    uint8_t *bytes = NULL;
    if (!exception) {
        *reply_size = js.JSObjectGetTypedArrayLength(self->ctx, reply, &exception);
        // The bytes pointer is the start of the view's buffer.
        bytes = js.JSObjectGetTypedArrayBytesPtr(self->ctx, reply, &exception);
        if (bytes) bytes += js.JSObjectGetTypedArrayByteOffset(self->ctx, reply, &exception);
    }
    if (exception) { describe(self->ctx, exception, error, error_size); return NULL; }
    return bytes;
}
