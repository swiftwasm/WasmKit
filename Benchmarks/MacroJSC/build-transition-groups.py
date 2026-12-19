"""Build exact-guest grouped-call diagnostics for the typed replay ABI.

Input is a validated WasmKit C emission, an existing typed record bundle,
its adapter library, and a profile of call edges. Public VM ingress is held
fixed. Grouped records can add native bodies visible only to native callers.
"""

import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import heapq
import json
from pathlib import Path
import re
import subprocess

BODY = re.compile(r"(?m)^(\w+) wk_f(\d+)\(wk_instance \*ctx([^\n]*)\) \{\n")
DECL = re.compile(r"(?m)^WK_LOCAL (\w+) wk_f(\d+)\(wk_instance \*ctx([^\n]*)\);$")
CALL = re.compile(r"\bwk_f(\d+)\(ctx(?=[,)])")
GLOBAL = re.compile(r"ctx->globals\[(\d+)\]")
INDIRECT = re.compile(
    r"\(\((?P<result>\w+) \(\*\)"
    r"\(wk_instance \*(?P<types>[^\n)]*)\)\)wk_indirect"
    r"\(ctx, (?P<selector>\(uint32_t\)s\d+), (?P<id>-?\d+)\)\)"
    r"\(ctx(?=[,)])"
)


def load_sources(source):
    bodies = {}
    declarations = {}
    first_defined = None
    for path in sorted(source.glob("functions_*.c")):
        text = path.read_text()
        for declaration in DECL.finditer(text):
            declarations[int(declaration[2])] = (declaration[1], declaration[3])
        matches = list(BODY.finditer(text))
        for match, following in zip(matches, [*matches[1:], None]):
            index = int(match[2])
            first_defined = index if first_defined is None else min(first_defined, index)
            declarations[index] = (match[1], match[3])
            body = text[match.end():following.start() if following else len(text)]
            if "wk_grow(" not in body and len(body) < 120_000:
                bodies[index] = body
    if first_defined is None:
        raise ValueError(f"No WasmKit C functions found in {source}")
    return bodies, declarations, first_defined


def select_group(targets, weights, roots, limit):
    # The profile provides weighting. The emitted code independently confirms
    # each eligible edge is a validated direct Wasm call.
    ranked = [
        (-weight, caller, callee)
        for (caller, callee), weight in weights.items()
        if caller in roots and callee in targets.get(caller, ())
    ]
    heapq.heapify(ranked)
    group = set()
    while ranked and len(group) < limit:
        _, caller, callee = heapq.heappop(ranked)
        additions = {caller, callee} - group
        if len(group) + len(additions) > limit:
            continue
        for function in sorted(additions):
            for target in targets[function] - group:
                weight = weights.get((function, target))
                if weight is not None:
                    heapq.heappush(ranked, (-weight, function, target))
        group.update(additions)
    if not group:
        raise ValueError("No profiled direct edges from selected VM ingress entries")
    return group


def transform(index, body, declarations, direct_targets):
    slots = {}
    referenced = set()

    def slot(kind, value):
        return slots.setdefault((kind, int(value)), len(slots) + 1)

    def prototype(function, grouped):
        result, parameters = declarations[function]
        prefix = "wk_group_" if grouped else "wk_f"
        return f"{result} {prefix}{function}(wk_instance *ctx, const wk_link *self{parameters})"

    def indirect(match):
        type_id = f"self[{slot('number', match['id'])}].number"
        selector = match["selector"]
        result = match["result"]
        signature = f"{result} (*)(wk_instance *, const wk_link *{match['types']})"
        return f"WK_BOUND_CALL(wk_indirect(ctx, {selector}, {type_id}), ({signature})"

    def direct(match):
        callee = int(match[1])
        ordinal = slot("target", callee)
        typed = callee in direct_targets
        referenced.add((callee, typed))
        if typed:
            return f"wk_group_{callee}(ctx, self[{ordinal}].target"
        return f"WK_BOUND_CALL(self[{ordinal}].target, (__typeof__(&wk_f{callee}))"

    body = GLOBAL.sub(lambda m: f"ctx->globals[self[{slot('number', m[1])}].number]", body)
    indirect_count = body.count("wk_indirect(")
    body, substituted = INDIRECT.subn(indirect, body)
    if substituted != indirect_count:
        raise ValueError(f"Unsupported indirect call in function {index}")
    body = CALL.sub(direct, body)
    prototypes = [prototype(function, grouped) + ";" for function, grouped in sorted(referenced)]
    source = "\n".join([*prototypes, prototype(index, True) + " {", body])
    record = [
        {"kind": kind, "value": value & 0xffffffff}
        for kind, value in slots
    ]
    return source, record


def build(directory, bundle, library, selected, direct_targets, bodies, declarations, existing, jobs):
    directory.mkdir(parents=True)
    (directory / "module.h").symlink_to(library.with_name("module.h"))
    (directory / "input.wasm").symlink_to(bundle / "input.wasm")
    records = existing.copy()
    sources = []
    emitted = []
    for index in sorted(selected):
        text, slots = transform(index, bodies[index], declarations, direct_targets)
        emitted.append(text)
        records[index] = {
            "index": index,
            "symbol": f"wk_group_{index}",
            "statements": existing.get(index, {}).get("statements", 0),
            "slots": slots,
        }
    metadata = [records[index] for index in sorted(records)]
    identity = hashlib.sha256(json.dumps(metadata, sort_keys=True).encode()).hexdigest()
    (directory / "records.json").write_text(json.dumps({"catalog": identity, "records": metadata}, separators=(",", ":")))
    (directory / "group.json").write_text(json.dumps(sorted(selected)))
    for start in range(0, len(emitted), 24):
        path = directory / f"functions_{start}.c"
        path.write_text('#include "module.h"\n' + "\n".join(emitted[start:start + 24]))
        sources.append(path)
    path = directory / "identity.c"
    path.write_text(f'const char wk_frozen_catalog_id[] = "{identity}";\n')
    sources.append(path)

    def compile_file(source):
        obj = source.with_suffix(".o")
        subprocess.run(["clang", "-std=gnu11", "-O2", "-ffp-contract=off", "-fPIC", "-c", source, "-o", obj], check=True)
        return obj

    with ThreadPoolExecutor(max_workers=jobs) as workers:
        objects = list(workers.map(compile_file, sources))
    subprocess.run(
        ["clang", "-shared", "-Wl,-z,defs", *objects, "-Wl,--no-as-needed", library, "-lm", "-o", directory / "regions.so"],
        check=True,
    )


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("source", type=Path, help="WasmKit aot --emit-only output for this exact guest")
    cli.add_argument("bundle", type=Path, help="Existing typed record directory containing input.wasm")
    cli.add_argument("library", type=Path, help="Existing cached-ABI library, with module.h alongside")
    cli.add_argument("profile", type=Path, help="Call-edge counts with the keys caller,callee")
    cli.add_argument("output", type=Path)
    cli.add_argument("--edge-indices", choices=("defined", "absolute"), required=True)
    cli.add_argument("--entry-minimum", type=int, default=64)
    cli.add_argument("--limit", type=int, default=320)
    cli.add_argument("--jobs", type=int, default=4)
    args = cli.parse_args()
    bodies, declarations, first_defined = load_sources(args.source)
    targets = {index: {int(m) for m in CALL.findall(body)} & bodies.keys() for index, body in bodies.items()}
    bundle = args.bundle.resolve()
    manifest = json.loads((bundle / "records.json").read_text())
    existing = {record["index"]: record for record in manifest["records"]}
    roots = {index for index, record in existing.items() if record["statements"] >= args.entry_minimum}
    if args.entry_minimum <= 0:
        cli.error("group-only records require a positive entry minimum")
    offset = first_defined if args.edge_indices == "defined" else 0
    weights = {}
    for edge, weight in json.loads(args.profile.read_text()).items():
        caller, callee = map(int, edge.split(","))
        weights[caller + offset, callee + offset] = weight
    group = select_group(targets, weights, roots, args.limit)
    controls = group & existing.keys()
    metadata = {
        "previously_native_bodies": len(controls),
        "grouped_bodies": len(group),
        "private_additions": len(group - existing.keys()),
        "public_vm_ingress_entries": len(roots),
        "profiled_internal_edge_weight": sum(
            weight for (caller, callee), weight in weights.items()
            if caller in group and callee in group and callee in targets[caller]
        ),
        "profiled_total_edge_weight": sum(weights.values()),
    }
    args.output.mkdir(parents=True)
    (args.output / "selection.json").write_text(json.dumps(metadata, indent=2) + "\n")
    print(json.dumps(metadata), flush=True)
    parameters = bodies, declarations, existing, args.jobs
    library = args.library.resolve()
    build(args.output / "baseline", bundle, library, controls, set(), *parameters)
    build(args.output / "fewer", bundle, library, group, group, *parameters)


if __name__ == "__main__":
    main()
