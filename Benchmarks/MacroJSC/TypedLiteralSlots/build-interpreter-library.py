"""Link a frozen typed catalog with precompiled interpreter call adapters."""

import argparse
import hashlib
import itertools
from pathlib import Path
import re
import shutil
import subprocess

SIGNATURE = re.compile(r"(?m)^WK_LOCAL (\w+) wk_f\d+\(wk_instance \*ctx([^)]*)\);")
SCALARS = ("uint32_t", "uint64_t", "float", "double")


def build(catalog, donors, output):
    subprocess.run(["sha256sum", "-c", catalog / "frozen.sha256"], check=True)
    types = set()
    for donor in donors:
        for result, tail in SIGNATURE.findall(donor.read_text()):
            parameters = tuple(
                re.sub(r" p\d+$", "", parameter) for parameter in tail.removeprefix(", ").split(", ")
            ) if tail else ()
            if result not in (*SCALARS, "void") or any(parameter not in SCALARS for parameter in parameters):
                raise ValueError(f"Unsupported scalar signature in {donor.name}: {result}{parameters}")
            types.add((result, parameters))

    # Additional scalar signatures allow a donor to serve a guest with
    # uncommon helper types, without inspecting holdouts at build time.
    for count in range(4):
        for parameters in itertools.product(SCALARS, repeat=count):
            for result in (*SCALARS, "void"):
                types.add((result, parameters))
    for count in range(4, 17):
        for parameter in SCALARS:
            for result in (*SCALARS, "void"):
                types.add((result, (parameter,) * count))
    for count in range(97):
        for result in ("void", "uint32_t"):
            types.add((result, ("uint32_t",) * count))

    output.mkdir()
    for name in ("module.h", "bodies.json"):
        shutil.copyfile(catalog / name, output / name)
    shutil.copyfile(Path(__file__).with_name("InterpreterBridge.c"), output / "Bridge.c")
    with (output / "Bridge.c").open("a") as stream:
        def write(line):
            stream.write(line + "\n")

        def encode(ty, expression):
            return {
                "float": f"wk_bits32({expression})",
                "double": f"wk_bits64({expression})",
            }.get(ty, expression)

        def decode(ty, expression):
            return {
                "float": f"wk_decode_f32({expression})",
                "double": f"wk_decode_f64({expression})",
            }.get(ty, f"({ty})({expression})")

        ordered = sorted(types)
        for index, (result, params) in enumerate(ordered):
            declarations = "".join(f", {ty} p{i}" for i, ty in enumerate(params))
            packed = ", ".join(encode(ty, f"p{i}") for i, ty in enumerate(params)) or "0"
            write(f"static {result} fallback_{index}(wk_instance *ctx, const wk_link *self{declarations}) {{")
            write(f"    const uint64_t args[] = {{ {packed} }};")
            write("    uint64_t out = 0;")
            write("    wk_bridge_interpret(ctx, self, args, &out);")
            if result != "void":
                write(f"    return {decode(result, 'out')};")
            write("}")
            prefix = ", ".join(("wk_instance *", "const wk_link *", *params))
            invocation = "".join(f", {decode(ty, f'args[{i}]')}" for i,ty in enumerate(params))
            call = f"(({result} (*)({prefix}))self[0].code)(ctx, self{invocation})"
            write(f"static void enter_{index}(wk_instance *ctx, const wk_link *self, const uint64_t *args, uint64_t *out) {{")
            write(f"    {call};" if result == "void" else f"    *out = {encode(result, call)};")
            write("}")

        write("static const char *const signatures[] = {")
        for result, params in ordered:
            write(f'    "{result}({",".join(params)})",')
        write("};")
        write("static void (*const fallback[])(void) = {")
        for index in range(len(ordered)):
            write(f"    (void (*)(void))fallback_{index},")
        write("};")
        write("static const wk_array_entry enter[] = {")
        for index in range(len(ordered)):
            write(f"    enter_{index},")
        write("};")

        write("""
    int wk_bridge_signature(const char *signature) {
        for (size_t i = 0; i < sizeof(signatures) / sizeof(signatures[0]); ++i) {
            if (!strcmp(signatures[i], signature)) return (int)i;
        }
        return -1;
    }

    void (*wk_bridge_fallback(unsigned signature))(void) {
        return signature < sizeof(fallback) / sizeof(fallback[0]) ? fallback[signature] : NULL;
    }

    int wk_bridge_invoke(unsigned signature, const wk_link *record,
        const wk_table_entry *table, uint64_t table_count, uint64_t *globals,
        uint8_t *memory, uint64_t memory_size, uint32_t depth, void *host, wk_vm_call call,
        const uint64_t *arguments, uint64_t *result) {
        if (signature >= sizeof(enter) / sizeof(enter[0])) return WK_INVALID_EXPORT;
        wk_bridge_frame frame = {host, call};
        wk_instance ctx = {
            .table = table, .table_count = table_count, .memory = memory,
            .memory_size = memory_size, .globals = globals, .opaque = &frame, .depth = depth,
        };
        int trap = setjmp(ctx.unwind);
        if (trap) return trap;
        enter[signature](&ctx, record, arguments, result);
        return 0;
    }
    """)
        identity = hashlib.sha256((output / "bodies.json").read_bytes()).hexdigest()
        write(f'const char wk_frozen_catalog_id[] = "{identity}";')


    objects = sorted(catalog.glob("body_*.o"))
    if not objects:
        raise ValueError("The frozen catalog has no body objects")
    library = output / "atlas.so"
    subprocess.run(
        ["clang", "-std=gnu11", "-O2", "-fPIC", "-shared", output / "Bridge.c", *objects, "-lm", "-o", library],
        check=True,
    )
    (output / "frozen.sha256").write_text("".join(
        f"{hashlib.sha256(path.read_bytes()).hexdigest()}  {path.resolve()}\n"
        for path in (output / "bodies.json", library)
    ))
    print(f"{len(types)} scalar call signatures")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("catalog", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--donor", type=Path, action="append", required=True, help="Validated donor module.c")
    args = parser.parse_args()
    build(args.catalog, args.donor, args.output)


if __name__ == "__main__":
    main()
