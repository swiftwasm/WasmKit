#!/usr/bin/env python3
"""Generate an ExtraSuite .wast covering addresses a linker filled in.

A linker writes each relocated value as a LEB128 padded to its full width, so that linking
again changes no body's length; a compiler writes its own constants minimally. Precompiled code
treats a padded constant or memory offset as a value to read from the module being loaded, which
is what lets it run after the data moved. WAT always encodes minimally, so the modules here are
assembled by hand: a baseline, and a later build whose data moved from 1024 to 2048 with decoy
bytes left at 1024. Functions named `$aot_...` in the later build must run natively and compute
with the new addresses, and `$interp_edited`, whose code differs from the baseline's, must not.
"""


def uleb(value):
    out = bytearray()
    while True:
        byte = value & 0x7F
        value >>= 7
        if value:
            out.append(byte | 0x80)
        else:
            out.append(byte)
            return bytes(out)


def sleb(value):
    out = bytearray()
    while True:
        byte = value & 0x7F
        value >>= 7
        if (value == 0 and not byte & 0x40) or (value == -1 and byte & 0x40):
            out.append(byte)
            return bytes(out)
        out.append(byte | 0x80)


def padded(value, width=5):
    """A LEB128 of `value` padded to `width` bytes, the way wasm-ld writes a relocation."""
    out = bytearray()
    for i in range(width):
        byte = (value >> (7 * i)) & 0x7F
        out.append(byte | (0x80 if i < width - 1 else 0))
    return bytes(out)


def vec(items):
    return uleb(len(items)) + b"".join(items)


def section(ident, payload):
    return bytes([ident]) + uleb(len(payload)) + payload


def name(text):
    return uleb(len(text)) + text.encode()


I32_CONST, I64_CONST, I32_LOAD, I32_ADD, I32_WRAP, END = 0x41, 0x42, 0x28, 0x6A, 0xA7, 0x0B


def const(value, pad):
    return bytes([I32_CONST]) + (padded(value) if pad else sleb(value))


def load(offset, pad):
    return bytes([I32_LOAD, 2]) + (padded(offset) if pad else uleb(offset))


def module(base, functions, data):
    """`functions` is a list of (name, body bytes), each of type [] -> [i32], all exported."""
    types = section(1, vec([b"\x60\x00\x01\x7f"]))
    funcs = section(3, vec([uleb(0)] * len(functions)))
    memory = section(5, vec([b"\x00\x01"]))
    exports = section(7, vec([name(n) + b"\x00" + uleb(i) for i, (n, _) in enumerate(functions)]))
    codes = section(10, vec([uleb(len(b"\x00" + body + bytes([END]))) + b"\x00" + body + bytes([END])
                             for _, body in functions]))
    segments = section(11, vec([b"\x00" + const(address, False) + bytes([END]) + vec([bytes([b]) for b in payload])
                                for address, payload in data]))
    names = vec([uleb(i) + name(n) for i, (n, _) in enumerate(functions)])
    name_section = section(0, name("name") + bytes([1]) + uleb(len(names)) + names)
    return b"\0asm\x01\0\0\0" + types + funcs + memory + exports + codes + segments + name_section


def words(*values):
    return b"".join(v.to_bytes(4, "little") for v in values)


def functions(base, edited_name, first=None):
    f = [
        # An address as an operand...
        ("aot_load_const", const(base, True) + load(0, False)),
        # ...as the offset of an access...
        ("aot_load_offset", const(0, False) + load(base + 4, True)),
        # ...twice, which is one hole.
        ("aot_same_twice", const(base, True) + load(0, False) + const(base, True) + load(4, False) + bytes([I32_ADD])),
        # A constant the compiler wrote, which stays a literal even where the data moved.
        ("aot_literal", const(1024, False)),
        # The address padded, and a constant the compiler wrote that equals it in the baseline: the
        # constant stays a literal after the data moved.
        ("aot_mixed", const(base, True) + load(0, False) + const(1024, False) + bytes([I32_ADD])),
        # The address loaded with another offset in the later build: other code.
        (edited_name, const(base, True) + load(4 if edited_name.startswith("aot") else 8, False)),
        # An `i64` address.
        ("aot_load_i64", bytes([I64_CONST]) + padded(base + 8, 10) + bytes([I32_WRAP]) + load(0, False)),
    ]
    return ([first] if first else []) + f


def escape(data):
    return "".join(f"\\{b:02x}" for b in data)


def binary_module(data):
    lines = [escape(data[i:i + 32]) for i in range(0, len(data), 32)]
    return "(module binary\n" + "\n".join(f'  "{line}"' for line in lines) + ")"


baseline = module(1024, functions(1024, "aot_edited"), [(1024, words(0x11111111, 0x22222222, 0x33333333))])
relinked = module(
    2048,
    functions(2048, "interp_edited", first=("interp_new", const(5, False))),
    [(1024, words(0xDEAD0001, 0xDEAD0002, 0xDEAD0003)), (2048, words(0x44444444, 0x55555555, 0x66666666))],
)


def i32(value):
    return f"(i32.const 0x{value:x})"


out = [
    ";; GENERATED FILE, DO NOT EDIT. Regenerate with:",
    ";;   python3 Tests/WasmKitTests/ExtraSuite/aot-relink/relink_constants.gen.py > Tests/WasmKitTests/ExtraSuite/aot-relink/relink_constants.wast",
    "",
    ";; The baseline, with its data at 1024.",
    binary_module(baseline),
    f'(assert_return (invoke "aot_load_const") {i32(0x11111111)})',
    f'(assert_return (invoke "aot_load_offset") {i32(0x22222222)})',
    f'(assert_return (invoke "aot_same_twice") {i32(0x33333333)})',
    f'(assert_return (invoke "aot_literal") {i32(1024)})',
    f'(assert_return (invoke "aot_mixed") {i32(0x11111111 + 1024)})',
    f'(assert_return (invoke "aot_edited") {i32(0x22222222)})',
    f'(assert_return (invoke "aot_load_i64") {i32(0x33333333)})',
    "",
    ";; A later build: its data moved to 2048, and 1024 holds other bytes.",
    binary_module(relinked),
    f'(assert_return (invoke "interp_new") {i32(5)})',
    f'(assert_return (invoke "aot_load_const") {i32(0x44444444)})',
    f'(assert_return (invoke "aot_load_offset") {i32(0x55555555)})',
    f'(assert_return (invoke "aot_same_twice") {i32(0x44444444 + 0x55555555)})',
    f'(assert_return (invoke "aot_literal") {i32(1024)})',
    f'(assert_return (invoke "aot_mixed") {i32(0x44444444 + 1024)})',
    f'(assert_return (invoke "interp_edited") {i32(0x66666666)})',
    f'(assert_return (invoke "aot_load_i64") {i32(0x66666666)})',
]
print("\n".join(out))
