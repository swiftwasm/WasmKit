import WasmParser
import WasmTypes

extension CEmitter {
    static let runtimeHeader =
        """
        #pragma once
        #include <stdint.h>
        #include <stddef.h>
        #include <stdlib.h>
        #include <string.h>
        #include <math.h>
        #include <setjmp.h>

        #if __BYTE_ORDER__ != __ORDER_LITTLE_ENDIAN__
        #error "WasmKit C AOT currently requires a little-endian host"
        #endif
        #define WK_LOCAL __attribute__((visibility("hidden")))

        enum {
            WK_UNREACHABLE = 1, WK_MEMORY, WK_INDIRECT, WK_STACK,
            WK_DIVIDE, WK_CONVERSION, WK_IMPORT, WK_INVALID_EXPORT,
            WK_OVERFLOW = WK_DIVIDE
        };
        typedef int (*wk_import)(void *, uint32_t, uint8_t *, uint64_t, const uint64_t *, uint64_t *);
        typedef struct {
            uint8_t *memory;
            uint64_t memory_size;
            uint64_t memory_limit;
            uint64_t *globals;
            wk_import import;
            void *opaque;
            jmp_buf unwind;
            uint32_t depth;
        } wk_instance;
        typedef struct { void (*code)(void); int32_t type; } wk_table_entry;

        _Noreturn static inline void wk_trap(wk_instance *ctx, int code) { longjmp(ctx->unwind, code); }
        static inline void wk_enter(wk_instance *ctx) {
            if (ctx->depth++ >= 512) wk_trap(ctx, WK_STACK);
        }
        static inline void wk_leave(wk_instance *ctx) { --ctx->depth; }
        #define WK_GUEST_MEMORY(ctx) (ctx)->memory, (ctx)->memory_size

        """ + memoryHelpers + """
            static inline uint32_t wk_grow(wk_instance *ctx, uint32_t pages) {
                uint64_t old = ctx->memory_size;
                uint64_t size = old + ((uint64_t)pages << 16);
                if (size > ctx->memory_limit) return UINT32_MAX;
                if (size != old) {
                    void *memory = realloc(ctx->memory, size);
                    if (!memory) return UINT32_MAX;
                    ctx->memory = memory;
                    memset(ctx->memory + old, 0, size - old);
                    ctx->memory_size = size;
                }
                return old >> 16;
            }
            WK_LOCAL void (*wk_indirect(wk_instance *, uint32_t, int32_t))(void);

            """ + numericHelpers

    /// Checked accesses to guest memory, which `WK_GUEST_MEMORY` gives the base and size of.
    static let memoryHelpers = """
        // An access is at most 8 GiB past the base, so the sum cannot wrap.
        static inline uint8_t *wk_checked(
            wk_instance *ctx, uint8_t *memory, uint64_t memory_size, uint64_t offset, uint64_t size) {
            if (__builtin_expect(offset + size > memory_size, 0)) wk_trap(ctx, WK_MEMORY);
            return memory + offset;
        }
        #define wk_address(ctx, offset, size) wk_checked(ctx, WK_GUEST_MEMORY(ctx), offset, size)
        #define WK_MEMORY_ACCESS(n) \\
            static inline uint##n##_t wk_checked_load##n( \\
                wk_instance *ctx, uint8_t *memory, uint64_t memory_size, uint64_t address) { \\
                uint##n##_t value; \\
                memcpy(&value, wk_checked(ctx, memory, memory_size, address, sizeof(value)), sizeof(value)); \\
                return value; \\
            } \\
            static inline void wk_checked_store##n( \\
                wk_instance *ctx, uint8_t *memory, uint64_t memory_size, uint64_t address, uint##n##_t value) { \\
                memcpy(wk_checked(ctx, memory, memory_size, address, sizeof(value)), &value, sizeof(value)); \\
            }
        WK_MEMORY_ACCESS(8)
        WK_MEMORY_ACCESS(16)
        WK_MEMORY_ACCESS(32)
        WK_MEMORY_ACCESS(64)
        #undef WK_MEMORY_ACCESS
        #define wk_load8(ctx, address) wk_checked_load8(ctx, WK_GUEST_MEMORY(ctx), address)
        #define wk_load16(ctx, address) wk_checked_load16(ctx, WK_GUEST_MEMORY(ctx), address)
        #define wk_load32(ctx, address) wk_checked_load32(ctx, WK_GUEST_MEMORY(ctx), address)
        #define wk_load64(ctx, address) wk_checked_load64(ctx, WK_GUEST_MEMORY(ctx), address)
        #define wk_store8(ctx, address, value) wk_checked_store8(ctx, WK_GUEST_MEMORY(ctx), address, value)
        #define wk_store16(ctx, address, value) wk_checked_store16(ctx, WK_GUEST_MEMORY(ctx), address, value)
        #define wk_store32(ctx, address, value) wk_checked_store32(ctx, WK_GUEST_MEMORY(ctx), address, value)
        #define wk_store64(ctx, address, value) wk_checked_store64(ctx, WK_GUEST_MEMORY(ctx), address, value)
        #define wk_copy(ctx, dst, src, size) \\
            wk_checked_copy(ctx, WK_GUEST_MEMORY(ctx), dst, src, size)
        #define wk_fill(ctx, dst, byte, size) \\
            wk_checked_fill(ctx, WK_GUEST_MEMORY(ctx), dst, byte, size)
        static inline void wk_checked_copy(
            wk_instance *ctx, uint8_t *memory, uint64_t memory_size, uint32_t dst, uint32_t src, uint32_t size) {
            uint8_t *to = wk_checked(ctx, memory, memory_size, dst, size);
            memmove(to, wk_checked(ctx, memory, memory_size, src, size), size);
        }
        static inline void wk_checked_fill(
            wk_instance *ctx, uint8_t *memory, uint64_t memory_size, uint32_t dst, uint32_t byte, uint32_t size) {
            memset(wk_checked(ctx, memory, memory_size, dst, size), (uint8_t)byte, size);
        }

        """

    static let numericHelpers = """
        static inline float wk_decode_f32(uint32_t bits) { float value; memcpy(&value, &bits, 4); return value; }
        static inline double wk_decode_f64(uint64_t bits) { double value; memcpy(&value, &bits, 8); return value; }
        static inline uint32_t wk_bits32(float value) { uint32_t bits; memcpy(&bits, &value, 4); return bits; }
        static inline uint64_t wk_bits64(double value) { uint64_t bits; memcpy(&bits, &value, 8); return bits; }
        #define WK_MIN_MAX(n, type) \\
            static inline type wk_min##n(type a, type b) { \\
                if (isnan(a) || isnan(b)) return a + b; \\
                if (a == b) return signbit(a) ? a : b; \\
                return a < b ? a : b; \\
            } \\
            static inline type wk_max##n(type a, type b) { \\
                if (isnan(a) || isnan(b)) return a + b; \\
                if (a == b) return signbit(a) ? b : a; \\
                return a > b ? a : b; \\
            }
        WK_MIN_MAX(32, float)
        WK_MIN_MAX(64, double)
        #undef WK_MIN_MAX

        #define WK_INT(n, min, bound) \\
            static inline uint##n##_t wk_divu##n(wk_instance *ctx, uint##n##_t a, uint##n##_t b) { \\
                if (!b) wk_trap(ctx, WK_DIVIDE); return a / b; \\
            } \\
            static inline uint##n##_t wk_remu##n(wk_instance *ctx, uint##n##_t a, uint##n##_t b) { \\
                if (!b) wk_trap(ctx, WK_DIVIDE); return a % b; \\
            } \\
            static inline uint##n##_t wk_divs##n(wk_instance *ctx, int##n##_t a, int##n##_t b) { \\
                if (!b) wk_trap(ctx, WK_DIVIDE); \\
                if (a == min && b == -1) wk_trap(ctx, WK_OVERFLOW); \\
                return a / b; \\
            } \\
            static inline uint##n##_t wk_rems##n(wk_instance *ctx, int##n##_t a, int##n##_t b) { \\
                if (!b) wk_trap(ctx, WK_DIVIDE); return b == -1 ? 0 : a % b; \\
            } \\
            static inline uint##n##_t wk_truncs##n(wk_instance *ctx, double value) { \\
                value = trunc(value); \\
                if (!(value >= -bound && value < bound)) wk_trap(ctx, isnan(value) ? WK_CONVERSION : WK_OVERFLOW); \\
                return (int##n##_t)value; \\
            } \\
            static inline uint##n##_t wk_truncu##n(wk_instance *ctx, double value) { \\
                value = trunc(value); \\
                if (!(value >= 0 && value < 2 * bound)) wk_trap(ctx, isnan(value) ? WK_CONVERSION : WK_OVERFLOW); \\
                return (uint##n##_t)value; \\
            }
        WK_INT(32, INT32_MIN, 0x1p31)
        WK_INT(64, INT64_MIN, 0x1p63)
        #undef WK_INT

        """

    static func stringLiteral(_ string: String) -> String {
        "\""
            + string.utf8.map {
                let value = Int($0)
                return "\\" + String(value >> 6) + String((value >> 3) & 7) + String(value & 7)
            }.joined() + "\""
    }

    static func constant(_ expression: ConstExpression) throws -> UInt64 {
        guard expression.count == 2, expression.last == .end else { throw AOTError("unsupported constant expression") }
        switch expression[0] {
        case .i32Const(let n): return UInt64(UInt32(bitPattern: n))
        case .i64Const(let n): return UInt64(bitPattern: n)
        case .f32Const(let n): return UInt64(n.bitPattern)
        case .f64Const(let n): return n.bitPattern
        default: throw AOTError("unsupported scalar constant expression")
        }
    }

    package func emitRuntime(to write: (String) throws -> Void, data: (ArraySlice<UInt8>) throws -> Void) throws {
        try write("#include \"module.h\"\n")
        try declarations(signatures.indices, to: write)
        for index in module.imports.indices {
            let type = signatures[index]
            let params = type.parameters.enumerated().map { Self.encode("p\($0.offset)", as: $0.element) }
            try write(
                """
                \(try Self.declaration(type, name: "wk_f\(index)")) {
                    uint64_t args[] = { \((params.isEmpty ? ["0"] : params).joined(separator: ", ")) }, result;
                    if (!ctx->import || ctx->import(ctx->opaque, \(index), ctx->memory, ctx->memory_size, args, &result))
                        wk_trap(ctx, WK_IMPORT);
                    \(type.results.first.map { "return \(Self.decode("result", as: $0));" } ?? "")
                }
                """ + "\n")
        }

        let tableSize = module.tableTypes.first?.limits.min ?? 0
        var elements: [UInt64: UInt32] = [:]
        for segment in module.elements {
            switch segment.mode {
            case .declarative: continue
            case .active(let table, let offset):
                guard table == 0 else { throw AOTError("unsupported table initializer") }
                let base = try Self.constant(offset)
                guard base <= tableSize, UInt64(segment.initializer.count) <= tableSize - base
                else { throw AOTError("table initializer out of bounds") }
                for (index, expression) in segment.initializer.enumerated() {
                    let entry = base + UInt64(index)
                    switch expression.first {
                    case .refFunc(let function): elements[entry] = function
                    case .refNull: elements.removeValue(forKey: entry)
                    default: throw AOTError("unsupported table initializer expression")
                    }
                }
            case .passive: throw AOTError("passive table segments are unsupported")
            }
        }
        try write("static const wk_table_entry wk_table[\(max(1, tableSize))] = {\n")
        for index in elements.keys.sorted() {
            let function = elements[index]!
            try write("[\(index)] = { (void (*)(void))wk_f\(function), \(typeIDs[signatures[Int(function)]]!) },\n")
        }
        try write(
            """
            };
            void (*wk_indirect(wk_instance *ctx, uint32_t index, int32_t type))(void) {
                if (index >= UINT64_C(\(tableSize)) || !wk_table[index].code || wk_table[index].type != type)
                    wk_trap(ctx, WK_INDIRECT);
                return wk_table[index].code;
            }
            extern const uint8_t wk_initial_data[];
            void wk_aot_destroy(wk_instance *ctx) {
                if (!ctx) return;
                free(ctx->memory);
                free(ctx->globals);
                free(ctx);
            }
            wk_instance *wk_aot_create(wk_import import, void *opaque) {
                wk_instance *ctx = calloc(1, sizeof(*ctx));
                if (!ctx) return NULL;
                ctx->import = import;
                ctx->opaque = opaque;
                ctx->memory_size = UINT64_C(\((module.memoryTypes.first?.min ?? 0) << 16));
                ctx->memory_limit = UINT64_C(\((module.memoryTypes.first.map { $0.max ?? 65536 } ?? 0) << 16));
                ctx->memory = calloc(1, ctx->memory_size ? ctx->memory_size : 1);
                ctx->globals = calloc(\(max(1, module.globals.count)), sizeof(*ctx->globals));
                if (!ctx->memory || !ctx->globals || setjmp(ctx->unwind)) {
                    wk_aot_destroy(ctx);
                    return NULL;
                }
            """ + "\n")
        for (index, global) in module.globals.enumerated() {
            _ = try Self.cType(global.type.valueType)
            try write("ctx->globals[\(index)] = UINT64_C(\(try Self.constant(global.initializer)));\n")
        }
        var dataOffset = 0
        for segment in module.data {
            guard case .active(let active) = segment, active.index == 0 else { throw AOTError("unsupported data segment") }
            let offset = try Self.constant(active.offset)
            try data(active.initializer)
            try write("memcpy(wk_address(ctx, UINT64_C(\(offset)), \(active.initializer.count)), wk_initial_data + \(dataOffset), \(active.initializer.count));\n")
            dataOffset += active.initializer.count
        }
        if let start = module.start { try write("wk_f\(start)(ctx);\n") }
        try write("return ctx;\n}\n")
        try write("int32_t wk_aot_export(const char *name) {\n")
        for export in module.exports {
            guard case .function(let index) = export.descriptor else { continue }
            guard !export.name.contains("\0") else { throw AOTError("NUL in export name") }
            try write("if (!strcmp(name, \(Self.stringLiteral(export.name)))) return \(index);\n")
        }
        try write(
            """
            return -1;
            }
            int wk_aot_call(wk_instance *ctx, uint32_t index, const uint64_t *args, uint64_t *result) {
                int trap = setjmp(ctx->unwind);
                if (trap) { ctx->depth = 0; return trap; }
                switch (index) {
            """ + "\n")
        var exported = Set<UInt32>()
        for export in module.exports {
            guard case .function(let index) = export.descriptor, exported.insert(index).inserted else { continue }
            let type = signatures[Int(index)]
            let arguments = type.parameters.enumerated().map { Self.decode("args[\($0.offset)]", as: $0.element) }
            let call = "wk_f\(index)(\((["ctx"] + arguments).joined(separator: ", ")))"
            let statement = type.results.first.map { "*result = \(Self.encode(call, as: $0))" } ?? call
            try write("case \(index): \(statement); return 0;\n")
        }
        try write("default: return WK_INVALID_EXPORT;\n}\n}\n")
    }
}
