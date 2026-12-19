import WasmParser
import WasmTypes
import _CWasmKit

extension CEmitter {
    /// Support code for accelerator bodies. Included after the numeric helpers
    /// that all C output shares.
    package static let acceleratorHeader =
        """
        #pragma once
        #include <stdint.h>
        #include <stddef.h>
        #include <string.h>
        #include <math.h>
        #include "_CWasmKit.h"
        #define WK_HIDDEN __attribute__((visibility("hidden")))
        enum {
            WK_UNREACHABLE = WK_TRAP_UNREACHABLE, WK_MEMORY = WK_TRAP_MEMORY,
            WK_DIVIDE = WK_TRAP_DIVIDE_BY_ZERO, WK_OVERFLOW = WK_TRAP_OVERFLOW, WK_CONVERSION = WK_TRAP_CONVERSION,
        };
        WK_HIDDEN _Noreturn __attribute__((cold)) void wk_trap(wk_instance *ctx, int trap);
        WK_HIDDEN _Noreturn __attribute__((cold)) void wk_trap_indirect(wk_instance *ctx, uint32_t index, uint64_t type);
        WK_HIDDEN void wk_call_vm(wk_instance *ctx, const wk_link *self, uint64_t *slots, uint64_t count);

        #if defined(__x86_64__)
        register uintptr_t wk_native_sp __asm__("rsp");
        #elif defined(__aarch64__)
        register uintptr_t wk_native_sp __asm__("sp");
        #else
        #error "unsupported accelerator target"
        #endif
        static inline void wk_enter(wk_instance *ctx) {
            if (__builtin_expect(wk_native_sp < ctx->stack_limit, 0)) wk_trap(ctx, WK_TRAP_STACK);
        }
        // A body keeps the memory's base and size in variables. `ctx` escapes
        // through calls, so the compiler could not tell that a guest store leaves
        // them alone. Only what can run `memory.grow` changes them.
        #define WK_GUEST_MEMORY(ctx) wk_memory, wk_memory_size
        #define WK_MEMORY_VARIABLES uint8_t *wk_memory = ctx->memory; uint64_t wk_memory_size = ctx->memory_size;
        #define WK_RELOAD_MEMORY() (wk_memory = ctx->memory, wk_memory_size = ctx->memory_size)
        #define WK_CALL_VOID(link, signature, ...) __extension__({ \\
            const wk_link *wk_callee = (link); \\
            ((__typeof__(signature 0))wk_callee[0].code)(ctx, wk_callee, ##__VA_ARGS__); \\
            WK_RELOAD_MEMORY(); })
        #define WK_CALL(link, signature, ...) __extension__({ \\
            const wk_link *wk_callee = (link); \\
            __auto_type wk_result = ((__typeof__(signature 0))wk_callee[0].code)(ctx, wk_callee, ##__VA_ARGS__); \\
            WK_RELOAD_MEMORY(); \\
            wk_result; })
        static inline const wk_link *wk_indirect(wk_instance *ctx, uint32_t index, uint64_t type) {
            // A null element has a type that matches no signature.
            if (__builtin_expect(index >= ctx->table_count || ctx->table[index].type != type, 0))
                wk_trap_indirect(ctx, index, type);
            return ctx->table[index].record;
        }
        #define wk_grow(ctx, pages) __extension__({ \\
            uint32_t wk_pages = wk_grow_memory(ctx, pages); \\
            WK_RELOAD_MEMORY(); \\
            wk_pages; })
        static inline uint32_t wk_grow_memory(wk_instance *ctx, uint32_t pages) {
            int64_t old = ctx->grow(ctx, pages);
            if (old == -2) wk_trap(ctx, WK_TRAP_PROPAGATE);
            return (uint32_t)old;
        }

        """ + memoryHelpers + numericHelpers

    /// The handler convention of this engine build, as a `WASMKIT_TC_USE` value.
    package static var handlerConvention: String {
        wasmkit_tc_calling_convention() == 1 ? "swiftasynccc" : "musttail"
    }

    package static let acceleratorRuntime = """
        #define _GNU_SOURCE
        #include "accelerator.h"
        #include <pthread.h>

        void wk_trap(wk_instance *ctx, int trap) {
            ctx->trap = trap;
            __builtin_longjmp(ctx->unwind, 1);
        }

        void wk_trap_indirect(wk_instance *ctx, uint32_t index, uint64_t type) {
            ctx->trap_detail[0] = index;
            ctx->trap_detail[1] = type;
            wk_trap(ctx, WK_TRAP_INDIRECT);
        }

        // Native recursion is bounded by the thread's own stack. The reserve is
        // for what a body calls without checking: the engine and host functions.
        static uintptr_t wk_stack_limit(void) {
            static _Thread_local uintptr_t limit;
            if (__builtin_expect(!limit, 0)) {
                size_t size = 0;
                uintptr_t low;
        #if defined(__APPLE__)
                size = pthread_get_stacksize_np(pthread_self());
                low = (uintptr_t)pthread_get_stackaddr_np(pthread_self()) - size;
        #else
                pthread_attr_t attributes;
                void *address = NULL;
                if (pthread_getattr_np(pthread_self(), &attributes) == 0) {
                    pthread_attr_getstack(&attributes, &address, &size);
                    pthread_attr_destroy(&attributes);
                }
                low = (uintptr_t)address;
        #endif
                if (!size) return UINTPTR_MAX;
                limit = low + (size / 4 < (256 << 10) ? size / 4 : (256 << 10));
            }
            return limit;
        }

        static inline void wk_check_table(wk_instance *ctx) {
            if (__builtin_expect(*ctx->table_epoch != ctx->mirrored_epoch, 0)) ctx->sync_table(ctx);
        }

        // Runs a VM function as a nested call on the same VM stack, above the
        // frame that native code was entered with. The frame links to that one,
        // so a backtrace continues through it.
        void wk_call_vm(wk_instance *ctx, const wk_link *self, uint64_t *slots, uint64_t count) {
            const wk_vm_target *vm = self[WK_RECORD_VM].vm;
            ctx->vm_calls++;
            if (!vm) {
                if (ctx->call_host(ctx, self[WK_RECORD_INDEX].bits, slots)) wk_trap(ctx, WK_TRAP_PROPAGATE);
                wk_check_table(ctx);
                return;
            }
            uint64_t *root = ctx->sp, *frame = root + vm->entry_offset;
            uint64_t *end = *(uint64_t **)((char *)ctx->state + ctx->stack_end_offset);
            if (end - frame <= (ptrdiff_t)vm->max_stack_height) wk_trap(ctx, WK_TRAP_STACK);
            for (uint64_t i = 0; i < count; i++) root[i] = slots[i];
            memcpy((char *)frame + vm->frame_init_offset, vm->frame_init_anchor + vm->frame_init_offset,
                   -3 * (ptrdiff_t)sizeof(uint64_t) - vm->frame_init_offset);
            frame[-3] = vm->function;
            frame[-2] = (uintptr_t)ctx->resume;
            frame[-1] = (uintptr_t)root;
            ctx->returned = 0;
            wasmkit_tc_start((wasmkit_tc_exec)(uintptr_t)vm->code[0], frame, vm->code + 1,
                             ctx->memory, ctx->memory_size, ctx->state);
            if (!ctx->returned) wk_trap(ctx, WK_TRAP_PROPAGATE);
            slots[0] = root[0];
            wk_check_table(ctx);
        }

        WASMKIT_TC_CC WK_HIDDEN void wk_resume(
            Sp sp, Pc pc, Md md, Ms ms, uint64_t ireg, double freg, WASMKIT_TC_CONTEXT void *state) {
            wk_instance *ctx = *(wk_instance **)pc;
            ctx->memory = md;
            ctx->memory_size = ms;
            ctx->returned = 1;
        }

        typedef void (*wk_thunk)(wk_instance *, const wk_link *, uint64_t *);

        static __attribute__((noinline)) int wk_activate(
            wk_instance *ctx, const uint64_t *operands, Sp sp, Md md, Ms ms, void *state) {
            void *unwind[5];
            void **outer_unwind = ctx->unwind;
            uint64_t *outer_sp = ctx->sp;
            void *outer_state = ctx->state;
            uintptr_t outer_limit = ctx->stack_limit;
            ctx->entries++;
            ctx->memory = md;
            ctx->memory_size = ms;
            ctx->sp = sp;
            ctx->state = state;
            ctx->unwind = unwind;
            ctx->stack_limit = wk_stack_limit();
            wk_check_table(ctx);
            int trap = 0;
            if (__builtin_setjmp(unwind)) {
                trap = ctx->trap;
            } else {
                ((wk_thunk)(uintptr_t)operands[2])(ctx, (const wk_link *)(uintptr_t)operands[1], sp - operands[3]);
            }
            ctx->unwind = outer_unwind;
            ctx->sp = outer_sp;
            ctx->state = outer_state;
            ctx->stack_limit = outer_limit;
            return trap;
        }

        WASMKIT_TC_CC WK_HIDDEN void wk_enter_native(
            Sp sp, Pc pc, Md md, Ms ms, uint64_t ireg, double freg, WASMKIT_TC_CONTEXT void *state) {
            uint64_t *operands = pc;
            wk_instance *ctx = (wk_instance *)(uintptr_t)operands[0];
            int trap = wk_activate(ctx, operands, sp, md, ms, state);
            if (__builtin_expect(trap != 0, 0)) {
                // Returning without a dispatch ends the VM loop, which then
                // finds the error in `state`.
                if (trap != WK_TRAP_PROPAGATE) ctx->raise(ctx, trap, state, sp, pc);
                return;
            }
            md = ctx->memory;
            ms = ctx->memory_size;
            WASMKIT_DEAD_ACCUMULATOR(uint64_t, dead_ireg);
            WASMKIT_DEAD_ACCUMULATOR(double, dead_freg);
            uint64_t *next = operands + 4;
            Sp caller = sp;
            if (__builtin_expect(!(sp[-2] & 1), 1)) {
                next = (uint64_t *)(uintptr_t)sp[-2];
                caller = (Sp)(uintptr_t)sp[-1];
            }
            WASMKIT_TC_MUSTTAIL return ((wasmkit_tc_exec)(uintptr_t)*next)(
                caller, next + 1, md, ms, dead_ireg, dead_freg, state);
        }

        extern WK_HIDDEN const wk_accelerator_entry wk_index[];
        extern WK_HIDDEN const uint64_t wk_index_count;
        extern WK_HIDDEN const wk_accelerator_shape wk_shapes[];
        extern WK_HIDDEN const uint64_t wk_shape_count;
        extern WK_HIDDEN const uint32_t wk_sites[];
        __attribute__((visibility("default"))) const wk_accelerator_info *wk_accelerator(void) {
            static wk_accelerator_info info;
            info = (wk_accelerator_info){
                .version = WASMKIT_ACCELERATOR_VERSION,
                .convention = WASMKIT_TC_CHOICE,
                .instance_size = sizeof(wk_instance),
                .count = wk_index_count,
                .entries = wk_index,
                .shape_count = wk_shape_count,
                .shapes = wk_shapes,
                .sites = wk_sites,
                .enter = (uintptr_t)wk_enter_native,
                .resume = (uintptr_t)wk_resume,
            };
            return &info;
        }

        """
}

extension CEmitter {
    private static func acceleratorDeclaration(_ type: FunctionType, name: String) throws -> String {
        let result = try type.results.first.map(cType) ?? "void"
        let parameters = try type.parameters.enumerated().map { ", \(try cType($0.element)) p\($0.offset)" }.joined()
        return "WK_HIDDEN \(result) \(name)(wk_instance *restrict ctx, const wk_link *restrict self\(parameters))"
    }

    /// Emits the body for a function, whose symbol is `name`.
    package func emitAcceleratorBody(_ index: Int, name: String) throws -> (key: (UInt64, UInt64), slots: Int, text: String, signatures: [FunctionType])? {
        guard let body = try AcceleratorBody.describe(index, in: module) else { return nil }
        let function = module.functions[index]
        guard var emitter = try? CFunctionEmitter(module: self, function: function, accelerated: body) else { return nil }
        var parser = ExpressionParser(code: function.code)
        while let visit = try parser.parse() {
            do { try visit(visitor: &emitter) } catch { return nil }
        }
        var signatures = [function.type]
        for slot in body.slots {
            switch slot {
            case .callee(let callee): signatures.append(self.signatures[Int(callee)])
            case .type(let type): signatures.append(type)
            case .global, .literal: break
            }
        }
        let text = try Self.acceleratorDeclaration(function.type, name: name) + " {\n" + emitter.finish() + "}\n"
        return (body.key, body.slots.count, text, signatures)
    }

    /// Where the addresses are in a function, for guests whose addresses are too small to be recognized.
    package func acceleratorShape(_ index: Int) throws -> (key: UInt64, addressSites: [Int])? {
        guard let body = try AcceleratorBody.describe(index, in: module), !body.addressSites.isEmpty,
            let key = try AcceleratorBody.shape(index, in: module)
        else { return nil }
        return (key, body.addressSites)
    }

    package func acceleratorKey(_ index: Int) throws -> (UInt64, UInt64)? {
        try AcceleratorBody.describe(index, in: module)?.key
    }

    /// Emits what converts between the typed convention and VM slots: an
    /// adapter that stands in for a function without a native body, and a thunk
    /// that enters a native body from the VM.
    package static func emitAcceleratorSignature(_ type: FunctionType, id: Int) throws -> (key: (UInt64, UInt64), text: String) {
        guard let key = AcceleratorBody.signatureKey(type) else { throw AOTError("unsupported signature") }
        let arguments = type.parameters.indices.map { ", p\($0)" }.joined()
        let encoded = type.parameters.enumerated().map { encode("p\($0.offset)", as: $0.element) }
        let decoded = type.parameters.enumerated().map { ", " + decode("slots[\($0.offset)]", as: $0.element) }.joined()
        let result = type.results.first
        let returned = result.map { "return \(decode("slots[0]", as: $0));" } ?? ""
        let cResult = try result.map(cType) ?? "void"
        let pointer = "\(cResult) (*)(wk_instance *, const wk_link *\(try type.parameters.map { ", " + (try cType($0)) }.joined()))"
        let call = "((\(pointer))self[0].code)(ctx, self\(decoded))"
        let text = """
            \(try acceleratorDeclaration(type, name: "wk_adapt_\(id)")) {
                wk_enter(ctx);
                const wk_link *bound = self;
                if (!self[WK_RECORD_VM].vm) {
                    bound = ctx->resolve(ctx, self[WK_RECORD_INDEX].bits);
                    if (!bound) wk_trap(ctx, WK_TRAP_PROPAGATE);
                    if (bound != self) {
                        \(result == nil ? "((\(pointer))bound[0].code)(ctx, bound\(arguments)); return;" : "return ((\(pointer))bound[0].code)(ctx, bound\(arguments));")
                    }
                }
                uint64_t slots[] = { \((encoded.isEmpty ? ["0"] : encoded).joined(separator: ", ")) };
                wk_call_vm(ctx, self, slots, \(encoded.count));
                \(returned)
            }
            WK_HIDDEN void wk_thunk_\(id)(wk_instance *ctx, const wk_link *self, uint64_t *slots) {
                \(result.map { "slots[0] = \(encode(call, as: $0));" } ?? "\(call);")
            }

            """
        return (key, text)
    }
}
